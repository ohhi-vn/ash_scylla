defmodule AshScylla.Search.Query.PlannerTest do
  @moduledoc "Tests for the query planner."
  use ExUnit.Case, async: true

  alias AshScylla.Search.Query.Parser
  alias AshScylla.Search.Query.Planner

  # Serves rows for a fixed in-memory index, keyed by the bound term param.
  # Rows use Xandra shape: [post_id, tf].
  defmodule IndexRepo do
    @postings %{
      "phoenix" => [["p1", 2], ["p2", 1]],
      "framework" => [["p2", 1], ["p3", 4]],
      "elixir" => [["p3", 1]],
      "phoenix\x1Fframework" => [["p2", 1]]
    }

    def query(cql, [term]) do
      assert cql =~ ~s(shard IN ()
      assert cql =~ "term = ?"
      assert cql =~ "SELECT post_id, tf"
      {:ok, %{rows: Map.get(@postings, term, [])}}
    end
  end

  defmodule EmptyRepo do
    def query(_cql, _params), do: {:ok, %{rows: []}}
  end

  defmodule FailingRepo do
    def query(_cql, _params), do: {:error, :boom}
  end

  # Forwards every executed CQL statement to the calling test process.
  defmodule CapturingRepo do
    def query(cql, _params) do
      send(self(), {:captured_cql, cql})
      {:ok, %{rows: []}}
    end
  end

  # Real AshScylla.Repo modules expose query_all/3; the planner must prefer it
  # so posting lists larger than one CQL page are never truncated.
  defmodule PagingRepo do
    def query(cql, params), do: send(self(), {:single_page_cql, cql, params})

    def query_all(cql, params, _opts) do
      send(self(), {:query_all_cql, cql, params})
      {:ok, %{rows: [["p1", 3]]}}
    end
  end

  describe "plan/4 - boolean semantics" do
    test "single term returns per-term scores" do
      {:ok, ast} = Parser.parse("phoenix")

      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok, %{"p1" => [{"phoenix", 2}], "p2" => [{"phoenix", 1}]}}
    end

    test "prefers query_all/3 when the repo supports full paging" do
      {:ok, ast} = Parser.parse("phoenix")
      assert Planner.plan(PagingRepo, "ks", ast) == {:ok, %{"p1" => [{"phoenix", 3}]}}
      assert_received {:query_all_cql, cql, ["phoenix"]}
      assert cql =~ "SELECT post_id, tf"
      refute_received {:single_page_cql, _, _}
    end

    test "implicit AND intersects posting lists" do
      {:ok, ast} = Parser.parse("phoenix framework")

      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok, %{"p2" => [{"framework", 1}, {"phoenix", 1}]}}
    end

    test "explicit AND behaves like implicit AND" do
      {:ok, implicit} = Parser.parse("phoenix framework")
      {:ok, explicit} = Parser.parse("phoenix AND framework")
      assert Planner.plan(IndexRepo, "ks", implicit) == Planner.plan(IndexRepo, "ks", explicit)
    end

    test "OR unions branches" do
      {:ok, ast} = Parser.parse("phoenix OR elixir")

      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok,
                %{"p1" => [{"phoenix", 2}], "p2" => [{"phoenix", 1}], "p3" => [{"elixir", 1}]}}
    end

    test "NOT excludes matching documents" do
      {:ok, ast} = Parser.parse("phoenix NOT framework")
      assert Planner.plan(IndexRepo, "ks", ast) == {:ok, %{"p1" => [{"phoenix", 2}]}}
    end

    test "minus prefix excludes matching documents" do
      {:ok, not_ast} = Parser.parse("phoenix NOT framework")
      {:ok, minus_ast} = Parser.parse("phoenix -framework")
      assert Planner.plan(IndexRepo, "ks", not_ast) == Planner.plan(IndexRepo, "ks", minus_ast)
    end

    test "NOT inside an OR branch only affects that branch" do
      {:ok, ast} = Parser.parse("elixir OR phoenix NOT framework")

      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok, %{"p1" => [{"phoenix", 2}], "p3" => [{"elixir", 1}]}}
    end

    test "phrase matches only documents with the words adjacent and in order" do
      {:ok, ast} = Parser.parse(~s("phoenix framework"))

      # p2 carries the bigram posting; p1 (phoenix only) and p3 (framework
      # only) cannot match even though the words exist elsewhere.
      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok,
                %{
                  "p2" => [
                    {"framework", 1},
                    {"phoenix", 1},
                    {"phoenix" <> <<0x1F>> <> "framework", 1}
                  ]
                }}
    end

    test "phrase rejects a document with the words in the wrong order" do
      defmodule ReversedRepo do
        def query(_cql, [term]) do
          postings = %{
            "phoenix" => [["p1", 1]],
            "framework" => [["p1", 1]],
            "phoenix\x1Fframework" => []
          }

          {:ok, %{rows: Map.get(postings, term, [])}}
        end
      end

      {:ok, ast} = Parser.parse(~s("phoenix framework"))
      assert Planner.plan(ReversedRepo, "ks", ast) == {:ok, %{}}
    end

    test "phrase with stop word reduces to remaining words" do
      {:ok, ast} = Parser.parse(~s("the phoenix"))

      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok, %{"p1" => [{"phoenix", 2}], "p2" => [{"phoenix", 1}]}}
    end
  end

  describe "plan/4 - grouping and negation" do
    test "parenthesized group is evaluated as one operand" do
      {:ok, ast} = Parser.parse("(phoenix OR elixir) AND framework")

      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok,
                %{
                  "p2" => [{"framework", 1}, {"phoenix", 1}],
                  "p3" => [{"elixir", 1}, {"framework", 4}]
                }}
    end

    test "negated group excludes every document it matches" do
      {:ok, ast} = Parser.parse("phoenix -(framework OR elixir)")

      assert Planner.plan(IndexRepo, "ks", ast) == {:ok, %{"p1" => [{"phoenix", 2}]}}
    end

    test "negated phrase excludes adjacent matches" do
      {:ok, ast} = Parser.parse(~s(phoenix NOT "phoenix framework"))

      assert Planner.plan(IndexRepo, "ks", ast) == {:ok, %{"p1" => [{"phoenix", 2}]}}
    end
  end

  describe "plan/4 - prefix expansion" do
    defmodule PrefixRepo do
      # Lexicon reads: `SELECT key ... WHERE scope = ? AND key >= ? ...`
      def query_all("SELECT key" <> _, ["term", _prefix | _], _opts) do
        {:ok, %{rows: [["elixir"], ["elixirs"]]}}
      end

      def query_all(cql, params, _opts), do: query(cql, params)

      def query(_cql, [term]) do
        postings = %{
          "elixir" => [["p1", 1]],
          "elixirs" => [["p1", 1], ["p2", 2]]
        }

        {:ok, %{rows: Map.get(postings, term, [])}}
      end
    end

    test "expands the vocabulary and unions the expanded postings" do
      {:ok, ast} = Parser.parse("elix*")

      assert Planner.plan(PrefixRepo, "ks", ast) ==
               {:ok,
                %{
                  "p1" => [{"elixir", 1}, {"elixirs", 1}],
                  "p2" => [{"elixirs", 2}]
                }}
    end

    test "prefix with no vocabulary matches nothing" do
      defmodule EmptyLexiconRepo do
        def query_all(_cql, _params, _opts), do: {:ok, %{rows: []}}
        def query(_cql, _params), do: {:ok, %{rows: []}}
      end

      {:ok, ast} = Parser.parse("zzz*")
      assert Planner.plan(EmptyLexiconRepo, "ks", ast) == {:ok, %{}}
    end

    test "over-broad prefix fails explicitly with the cap" do
      defmodule WideLexiconRepo do
        def query_all("SELECT key" <> _, _params, _opts) do
          {:ok, %{rows: [["a1"], ["a2"], ["a3"]]}}
        end

        def query_all(cql, params, _opts), do: query(cql, params)
        def query(_cql, _params), do: {:ok, %{rows: []}}
      end

      {:ok, ast} = Parser.parse("el*")

      assert Planner.plan(WideLexiconRepo, "ks", ast, prefix_expansion_limit: 2) ==
               {:error, {:prefix_expansion_limit, "el", 2}}
    end

    test "rejects a non-positive expansion limit" do
      {:ok, ast} = Parser.parse("a*")

      assert Planner.plan(IndexRepo, "ks", ast, prefix_expansion_limit: 0) ==
               {:error, :invalid_prefix_expansion_limit}
    end
  end

  describe "plan/4 - field scoping" do
    defmodule ScopedRepo do
      @doc_postings %{"elixir" => [["p1", 1], ["p2", 3]]}
      @field_postings %{
        "title" => %{"elixir" => [["p1", 1]]},
        "body" => %{"elixir" => [["p2", 3]]}
      }

      def query(_cql, [term]) do
        {:ok, %{rows: Map.get(@doc_postings, term, [])}}
      end

      def query(_cql, [field, term]) do
        {:ok, %{rows: get_in(@field_postings, [field, term]) || []}}
      end
    end

    test "reads only the scoped field's postings" do
      {:ok, ast} = Parser.parse("title:elixir")

      assert Planner.plan(ScopedRepo, "ks", ast) == {:ok, %{"p1" => [{"elixir", 1}]}}
    end

    test "scoped results equal the unscoped result filtered to the field" do
      {:ok, scoped} = Parser.parse("body:elixir")
      {:ok, unscoped} = Parser.parse("elixir")

      assert Planner.plan(ScopedRepo, "ks", unscoped) ==
               {:ok, %{"p1" => [{"elixir", 1}], "p2" => [{"elixir", 3}]}}

      assert Planner.plan(ScopedRepo, "ks", scoped) == {:ok, %{"p2" => [{"elixir", 3}]}}
    end

    test "scoped fetch uses the per-field table with the field bound" do
      defmodule FieldCapturingRepo do
        def query(cql, params) do
          send(self(), {:field_query, cql, params})
          {:ok, %{rows: []}}
        end
      end

      {:ok, ast} = Parser.parse("title:elixir")
      assert Planner.plan(FieldCapturingRepo, "ks", ast) == {:ok, %{}}

      assert_received {:field_query, cql, ["title", "elixir"]}
      assert cql =~ "search_post_field_terms"
      assert cql =~ "field = ?"
      assert cql =~ "term = ?"
      refute cql =~ ~r/FROM .*search_post_terms/
    end

    test "scoped phrase intersects the field's bigrams" do
      defmodule ScopedPhraseRepo do
        def query(_cql, [_field, term]) do
          postings = %{
            "phoenix" => [["p1", 1], ["p2", 1]],
            "framework" => [["p1", 1], ["p2", 1]],
            "phoenix\x1Fframework" => [["p1", 1]]
          }

          {:ok, %{rows: Map.get(postings, term, [])}}
        end
      end

      {:ok, ast} = Parser.parse(~s(title:"phoenix framework"))

      assert Planner.plan(ScopedPhraseRepo, "ks", ast) ==
               {:ok,
                %{
                  "p1" => [
                    {"framework", 1},
                    {"phoenix", 1},
                    {"phoenix" <> <<0x1F>> <> "framework", 1}
                  ]
                }}
    end
  end

  describe "plan/4 - field weights" do
    defmodule WeightedRepo do
      @doc_postings %{"elixir" => [["p1", 3], ["p2", 1]]}
      @field_postings %{
        "title" => %{"elixir" => [["p1", 2]]},
        "body" => %{"elixir" => [["p1", 1], ["p2", 1]]}
      }

      def query(_cql, [term]) do
        {:ok, %{rows: Map.get(@doc_postings, term, [])}}
      end

      def query(_cql, [field, term]) do
        send(self(), {:field_fetch, field, term})
        {:ok, %{rows: get_in(@field_postings, [field, term]) || []}}
      end
    end

    test "no weights leaves scores identical and fetches no field postings" do
      {:ok, ast} = Parser.parse("elixir")

      expected = {:ok, %{"p1" => [{"elixir", 3}], "p2" => [{"elixir", 1}]}}

      assert Planner.plan(WeightedRepo, "ks", ast) == expected
      refute_received {:field_fetch, _, _}

      # A weight of exactly 1.0 is the default: no per-field fetch either.
      assert Planner.plan(WeightedRepo, "ks", ast, field_weights: %{title: 1.0}) == expected
      refute_received {:field_fetch, _, _}
    end

    test "weights scale each field's contribution" do
      {:ok, ast} = Parser.parse("elixir")

      # p1: doc total 3 = title 2 + body 1 → 2*3 + 1 = 7.
      assert Planner.plan(WeightedRepo, "ks", ast, field_weights: %{title: 3}) ==
               {:ok, %{"p1" => [{"elixir", 7}], "p2" => [{"elixir", 1}]}}

      assert_received {:field_fetch, "title", "elixir"}
    end

    test "a zero weight removes the field's contribution" do
      {:ok, ast} = Parser.parse("elixir")

      # p1: 3 + (0 - 1) * 2 = 1.
      assert Planner.plan(WeightedRepo, "ks", ast, field_weights: %{title: 0}) ==
               {:ok, %{"p1" => [{"elixir", 1}], "p2" => [{"elixir", 1}]}}
    end

    test "field-scoped terms are multiplied by the scoped field's weight" do
      {:ok, ast} = Parser.parse("title:elixir")

      assert Planner.plan(WeightedRepo, "ks", ast, field_weights: %{title: 2}) ==
               {:ok, %{"p1" => [{"elixir", 4}]}}
    end
  end

  describe "plan/4 - analysis edge cases" do
    test "stop word alongside positive terms is dropped, not constraining" do
      {:ok, ast} = Parser.parse("the phoenix")

      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok, %{"p1" => [{"phoenix", 2}], "p2" => [{"phoenix", 1}]}}
    end

    test "unknown positive term constrains AND to empty result" do
      {:ok, ast} = Parser.parse("phoenix unknownword")
      assert Planner.plan(IndexRepo, "ks", ast) == {:ok, %{}}
    end

    test "pure negative query returns :missing_positive_term" do
      {:ok, ast} = Parser.parse("-framework")
      assert Planner.plan(IndexRepo, "ks", ast) == {:error, :missing_positive_term}
    end

    test "stop-word-only query returns :missing_positive_term" do
      {:ok, ast} = Parser.parse("the")
      assert Planner.plan(EmptyRepo, "ks", ast) == {:error, :missing_positive_term}
    end

    test "empty results for single term against empty index" do
      {:ok, ast} = Parser.parse("hello")
      assert Planner.plan(EmptyRepo, "ks", ast) == {:ok, %{}}
    end
  end

  describe "plan/4 - options and errors" do
    test "propagates repo errors" do
      {:ok, ast} = Parser.parse("hello")
      assert Planner.plan(FailingRepo, "ks", ast) == {:error, :boom}
    end

    test "rejects invalid num_shards" do
      {:ok, ast} = Parser.parse("hello")
      assert Planner.plan(EmptyRepo, "ks", ast, num_shards: 0) == {:error, :invalid_num_shards}
      assert Planner.plan(EmptyRepo, "ks", ast, num_shards: -3) == {:error, :invalid_num_shards}
    end

    test "respects custom num_shards in CQL" do
      {:ok, ast} = Parser.parse("hello")

      assert Planner.plan(CapturingRepo, "ks", ast, num_shards: 4) == {:ok, %{}}
      assert_received {:captured_cql, cql}
      assert cql =~ "shard IN (0, 1, 2, 3)"
      refute cql =~ "shard IN (0, 1, 2, 3,"
    end

    test "issues one query per analyzed term" do
      {:ok, ast} = Parser.parse("phoenix framework")

      assert Planner.plan(IndexRepo, "ks", ast) ==
               {:ok, %{"p2" => [{"framework", 1}, {"phoenix", 1}]}}
    end
  end
end
