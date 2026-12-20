defmodule AshScylla.Search.Query.PlannerBranchesTest do
  @moduledoc """
  Covers planner branches the happy-path tests do not reach: prefix expansion,
  field scoping and weighting, rarest-first fallbacks, and worker failures.
  """

  use ExUnit.Case, async: true

  alias AshScylla.Search.Query.{Parser, Planner}

  defmodule Fake do
    @moduledoc false

    @doc_freqs %{"first" => 1, "second" => 5}

    @postings %{
      "first" => [["p1", 2]],
      "second" => [["p1", 1], ["p2", 1]]
    }

    @field_postings %{
      {"title", "first"} => [["p1", 3]],
      {"title", "second"} => [["p1", 2]],
      {"body", "first"} => [["p1", 1]]
    }

    @vocabulary ["apricot", "avocado"]

    def query_all(mode, cql, params) do
      cond do
        String.contains?(cql, "SELECT key FROM") ->
          vocabulary(mode)

        String.contains?(cql, "SELECT key, count") ->
          stats(params)

        String.contains?(cql, "post_id IN") ->
          candidate(mode, params)

        String.contains?(cql, "search_post_field_terms") ->
          field(mode, params)

        String.contains?(cql, "search_post_terms") ->
          term(mode, params)

        true ->
          {:ok, %{rows: []}}
      end
    end

    defp vocabulary(:empty_vocabulary), do: {:ok, %{rows: []}}
    defp vocabulary(:vocab_error), do: {:error, :vocab_boom}
    defp vocabulary(_mode), do: {:ok, %{rows: Enum.map(@vocabulary, &[&1])}}

    defp stats([_scope | keys]) do
      rows =
        for key <- keys, Map.has_key?(@doc_freqs, key) do
          [key, Map.fetch!(@doc_freqs, key)]
        end

      {:ok, %{rows: rows}}
    end

    defp candidate(mode, [term | _ids]) do
      if mode in [:candidate_fail, :candidate_and_fallback_fail] and term == "second" do
        {:error, :candidate_boom}
      else
        {:ok, %{rows: Map.get(@postings, term, [])}}
      end
    end

    defp field(:field_error, _params), do: {:error, :field_boom}

    defp field(_mode, [field, term]) do
      {:ok, %{rows: Map.get(@field_postings, {field, term}, [])}}
    end

    defp term(:rarest_empty, ["first"]), do: {:ok, %{rows: []}}
    defp term(:rarest_fail, ["first"]), do: {:error, :rarest_boom}
    defp term(:candidate_and_fallback_fail, ["second"]), do: {:error, :fallback_boom}
    defp term(:union_term_error, ["apricot"]), do: {:error, :union_boom}

    defp term(_mode, [term]) do
      {:ok, %{rows: Map.get(@postings, term, [])}}
    end
  end

  defmodule HappyRepo do
    @moduledoc false
    def query_all(cql, params, _opts), do: Fake.query_all(:happy, cql, params)
  end

  defmodule RarestEmptyRepo do
    @moduledoc false
    def query_all(cql, params, _opts), do: Fake.query_all(:rarest_empty, cql, params)
  end

  defmodule RarestFailRepo do
    @moduledoc false
    def query_all(cql, params, _opts), do: Fake.query_all(:rarest_fail, cql, params)
  end

  defmodule CandidateFailRepo do
    @moduledoc false
    def query_all(cql, params, _opts), do: Fake.query_all(:candidate_fail, cql, params)
  end

  defmodule AllFailRepo do
    @moduledoc false
    def query_all(cql, params, _opts),
      do: Fake.query_all(:candidate_and_fallback_fail, cql, params)
  end

  defmodule FieldErrorRepo do
    @moduledoc false
    def query_all(cql, params, _opts), do: Fake.query_all(:field_error, cql, params)
  end

  defmodule UnionErrorRepo do
    @moduledoc false
    def query_all(cql, params, _opts), do: Fake.query_all(:union_term_error, cql, params)
  end

  defmodule EmptyVocabularyRepo do
    @moduledoc false
    def query_all(cql, params, _opts), do: Fake.query_all(:empty_vocabulary, cql, params)
  end

  defmodule VocabularyErrorRepo do
    @moduledoc false
    def query_all(cql, params, _opts), do: Fake.query_all(:vocab_error, cql, params)
  end

  # A repo that predates the query_all/3 paging contract.
  defmodule LegacyRepo do
    @moduledoc false
    def query(_cql, ["term" | _params]), do: {:ok, %Xandra.Page{content: [["apricot"]]}}
    def query(_cql, _params), do: {:ok, %Xandra.Page{content: [["p1", 1]]}}
  end

  defp plan(repo, query, opts \\ []) do
    {:ok, ast} = Parser.parse(query)
    Planner.plan(repo, "ks", ast, opts)
  end

  describe "prefix expansion" do
    test "a prefix that analyzes to nothing is neutral" do
      assert plan(HappyRepo, "the*") == {:error, :missing_positive_term}
    end

    test "a prefix expands to the vocabulary and unions the postings" do
      assert {:ok, _results} = plan(HappyRepo, "ap*")
    end

    test "a term fetch failure during expansion propagates" do
      assert plan(UnionErrorRepo, "ap*") == {:error, :union_boom}
    end

    test "a field-scoped prefix that analyzes to nothing is neutral" do
      assert plan(HappyRepo, "title:the*") == {:error, :missing_positive_term}
    end

    test "a field-scoped prefix expands against the field postings" do
      assert {:ok, _results} = plan(HappyRepo, "title:ap*")
    end

    test "a prefix that expands to nothing yields no matches" do
      assert plan(EmptyVocabularyRepo, "title:ap*") == {:ok, %{}}
    end

    test "a vocabulary read failure propagates" do
      assert plan(VocabularyErrorRepo, "title:ap*") == {:error, :vocab_boom}
    end

    test "a field fetch failure during expansion propagates" do
      assert plan(FieldErrorRepo, "title:ap*") == {:error, :field_boom}
    end

    test "a repo without query_all/3 reads the vocabulary through query/2" do
      assert {:ok, %{"p1" => [{"apricot", 1}]}} = plan(LegacyRepo, "ap*")
    end
  end

  describe "field scoping and weights" do
    test "a field-scoped term reads only that field" do
      assert plan(HappyRepo, "title:first") == {:ok, %{"p1" => [{"first", 3}]}}
    end

    test "a field-scoped term that analyzes to nothing is neutral" do
      assert plan(HappyRepo, "title:the") == {:error, :missing_positive_term}
    end

    test "a field fetch failure propagates" do
      assert plan(FieldErrorRepo, "title:first") == {:error, :field_boom}
    end

    test "a field weight multiplies the scoped term frequency" do
      assert plan(HappyRepo, "title:first", field_weights: %{"title" => 2}) ==
               {:ok, %{"p1" => [{"first", 6}]}}
    end

    test "a non-map weight list is ignored" do
      assert plan(HappyRepo, "first", field_weights: :bogus) == {:ok, %{"p1" => [{"first", 2}]}}
    end

    test "a field fetch failure while weighting propagates" do
      assert plan(FieldErrorRepo, "first", field_weights: %{"title" => 2}) ==
               {:error, :field_boom}
    end

    test "a group scope applies to every leaf, including negated ones" do
      assert {:ok, _results} = plan(HappyRepo, "title:(first NOT second)")
    end

    test "a nested scope keeps its innermost field" do
      assert {:ok, _results} = plan(HappyRepo, "title:body:first")
    end

    test "a field-scoped group keeps nested field scopes" do
      assert {:ok, _results} = plan(HappyRepo, "title:(body:first)")
    end
  end

  describe "rarest-first intersection" do
    test "the rarest term is fetched fully, then candidates restrict the rest" do
      assert plan(HappyRepo, "first second") == {:ok, %{"p1" => [{"first", 2}, {"second", 1}]}}
    end

    test "an empty rarest posting list makes the whole group empty" do
      assert plan(RarestEmptyRepo, "first second") == {:ok, %{}}
    end

    test "a rarest term fetch failure propagates" do
      assert plan(RarestFailRepo, "first second") == {:error, :rarest_boom}
    end

    test "a candidate fetch failure falls back to the unrestricted fetch" do
      assert plan(CandidateFailRepo, "first second") ==
               {:ok, %{"p1" => [{"first", 2}, {"second", 1}]}}
    end

    test "a candidate and fallback failure propagates" do
      assert plan(AllFailRepo, "first second") == {:error, :fallback_boom}
    end
  end
end
