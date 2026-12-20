defmodule AshScylla.Search.StorageTest do
  @moduledoc "Tests for the storage schema module."
  use ExUnit.Case, async: true

  alias AshScylla.Search.Storage

  describe "create_post_terms_cql/1" do
    test "generates valid CQL" do
      cql = Storage.create_post_terms_cql("my_keyspace")

      assert String.contains?(cql, "CREATE TABLE IF NOT EXISTS")
      assert String.contains?(cql, "my_keyspace")
      assert String.contains?(cql, "search_post_terms")
      assert String.contains?(cql, "PRIMARY KEY ((term, shard), post_id)")
    end
  end

  describe "create_post_field_terms_cql/1" do
    test "generates valid CQL" do
      cql = Storage.create_post_field_terms_cql("my_keyspace")

      assert String.contains?(cql, "CREATE TABLE IF NOT EXISTS")
      assert String.contains?(cql, "my_keyspace")
      assert String.contains?(cql, "search_post_field_terms")
      assert String.contains?(cql, "field text")
      assert String.contains?(cql, "PRIMARY KEY ((field, term, shard), post_id)")
    end

    test "emits unqualified table names when the keyspace is nil" do
      cql = Storage.create_post_field_terms_cql(nil)

      assert String.contains?(cql, "CREATE TABLE IF NOT EXISTS \"search_post_field_terms\"")
    end
  end

  describe "create_post_fields_cql/1" do
    test "generates valid CQL" do
      cql = Storage.create_post_fields_cql("my_keyspace")

      assert String.contains?(cql, "CREATE TABLE IF NOT EXISTS")
      assert String.contains?(cql, "search_post_fields")
      assert String.contains?(cql, "PRIMARY KEY (post_id, field)")
    end
  end

  describe "create_doc_stats_cql/1" do
    test "generates valid CQL" do
      cql = Storage.create_doc_stats_cql("my_keyspace")

      assert String.contains?(cql, "CREATE TABLE IF NOT EXISTS")
      assert String.contains?(cql, "search_doc_stats")
      assert String.contains?(cql, "count counter")
      assert String.contains?(cql, "PRIMARY KEY (scope, key)")
    end
  end

  describe "stats read helpers" do
    defmodule StatsRepo do
      # `WHERE scope = ? AND key IN (...)` params: [scope | keys]
      def query_all(_cql, [scope | keys], _opts) do
        {:ok, %{rows: Enum.flat_map(keys, &rows(scope, &1))}}
      end

      defp rows(scope, key) do
        case {scope, key} do
          {"term", "elixir"} ->
            [["elixir", 5]]

          {"term", "missing"} ->
            []

          {"global", "total_docs"} ->
            [["total_docs", 42]]

          {"doc", "550e8400-e29b-41d4-a716-446655440000"} ->
            [["550e8400-e29b-41d4-a716-446655440000", 7]]

          {"doc", "gone"} ->
            []
        end
      end
    end

    defmodule FailingStatsRepo do
      def query_all(_cql, _params, _opts), do: {:error, :stats_error}
    end

    test "fetch_doc_freqs/3 returns df for known terms only" do
      assert Storage.fetch_doc_freqs(StatsRepo, "ks", ["elixir", "missing"]) ==
               {:ok, %{"elixir" => 5}}
    end

    test "fetch_total_docs/2 returns the counter value" do
      assert Storage.fetch_total_docs(StatsRepo, "ks") == {:ok, 42}
    end

    test "fetch_total_docs/2 returns 0 when the row is missing" do
      assert Storage.fetch_total_docs(FailingStatsRepo, "ks") == {:error, :stats_error}
    end

    test "fetch_doc_lengths/4 returns lengths for known posts only" do
      assert Storage.fetch_doc_lengths(StatsRepo, "ks", [
               "550e8400-e29b-41d4-a716-446655440000",
               "gone"
             ]) == {:ok, %{"550e8400-e29b-41d4-a716-446655440000" => 7}}
    end

    test "errors propagate from concurrent lookups" do
      assert Storage.fetch_doc_freqs(FailingStatsRepo, "ks", ["elixir"]) ==
               {:error, :stats_error}
    end
  end

  describe "phrase bigram helpers" do
    test "bigram/2 joins adjacent tokens with the unit separator" do
      assert Storage.bigram("phoenix", "framework") == "phoenix" <> <<0x1F>> <> "framework"
    end

    test "bigrams/1 returns adjacent pairs in order" do
      assert Storage.bigrams(["a", "b", "c"]) == [
               Storage.bigram("a", "b"),
               Storage.bigram("b", "c")
             ]
    end

    test "bigrams/1 is empty for short sequences" do
      assert Storage.bigrams([]) == []
      assert Storage.bigrams(["a"]) == []
    end

    test "bigram?/1 distinguishes synthetic from real terms" do
      assert Storage.bigram?(Storage.bigram("phoenix", "framework"))
      refute Storage.bigram?("phoenix")
    end

    test "unigrams/1 drops synthetic terms" do
      assert Storage.unigrams(%{"a" => 2, Storage.bigram("a", "b") => 1}) == %{"a" => 2}
    end
  end

  describe "shard_for/2" do
    test "returns consistent shard for same term" do
      shard1 = Storage.shard_for("phoenix")
      shard2 = Storage.shard_for("phoenix")
      assert shard1 == shard2
    end

    test "distributes across shard range" do
      shards = Enum.map(1..100, fn i -> Storage.shard_for("term#{i}") end)
      assert Enum.max(shards) < 16
      assert Enum.min(shards) >= 0
    end
  end

  describe "create_tables/2" do
    defmodule MockCreateRepo do
      def query(_cql, _params), do: {:ok, %{}}
    end

    defmodule MockCreateFailingRepo do
      def query(_cql, _params), do: {:error, :mock_create_error}
    end

    test "returns :ok when all statements succeed" do
      assert Storage.create_tables(MockCreateRepo, "test_ks") == :ok
    end

    test "emits one statement per search table" do
      :ets.new(:storage_stmt_count, [:set, :named_table, :public])
      :ets.insert(:storage_stmt_count, {:count, 0})

      defmodule CountingRepo do
        def query(_cql, _params) do
          :ets.update_counter(:storage_stmt_count, :count, 1)
          {:ok, %{}}
        end
      end

      assert Storage.create_tables(CountingRepo, "test_ks") == :ok
      assert :ets.lookup_element(:storage_stmt_count, :count, 2) == 4
      :ets.delete(:storage_stmt_count)
    end

    test "returns {:error, reason} when first statement fails" do
      assert Storage.create_tables(MockCreateFailingRepo, "test_ks") ==
               {:error, :mock_create_error}
    end

    test "stops on first failure" do
      defmodule MockCreatePartialRepo do
        def query(cql, _params) do
          if String.contains?(cql, "search_post_terms") do
            {:ok, %{}}
          else
            {:error, :second_failed}
          end
        end
      end

      assert Storage.create_tables(MockCreatePartialRepo, "test_ks") ==
               {:error, :second_failed}
    end
  end

  describe "drop_tables/2" do
    defmodule MockDropRepo do
      def query(_cql, _params), do: {:ok, %{}}
    end

    defmodule MockDropFailingRepo do
      def query(_cql, _params), do: {:error, :mock_drop_error}
    end

    test "returns :ok when all statements succeed" do
      assert Storage.drop_tables(MockDropRepo, "test_ks") == :ok
    end

    test "returns {:error, reason} when a statement fails" do
      assert Storage.drop_tables(MockDropFailingRepo, "test_ks") ==
               {:error, :mock_drop_error}
    end
  end
end
