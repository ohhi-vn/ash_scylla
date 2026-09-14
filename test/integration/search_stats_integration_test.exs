defmodule AshScylla.SearchStatsIntegrationTest do
  @moduledoc """
  Integration tests for index-time document statistics: indexing, updating,
  and deleting documents keeps `search_doc_stats` consistent.

  Requires a running ScyllaDB instance via SCYLLA_DIRECT. Tagged :integration
  and excluded from default test runs.
  """

  use ExUnit.Case, async: false

  require Logger

  alias AshScylla.Search.{Indexer, Storage}

  @moduletag :integration

  defmodule StatsRepo do
    use AshScylla.Repo, otp_app: :ash_scylla
  end

  defp direct_connect?, do: System.get_env("SCYLLA_DIRECT") != nil

  defp scylla_nodes do
    host = System.get_env("SCYLLA_HOST") || "127.0.0.1"
    port = System.get_env("SCYLLA_PORT") || "9042"
    ["#{host}:#{port}"]
  end

  defp test_keyspace, do: "ash_scylla_search_stats_test"

  @uuid_a "550e8400-e29b-41d4-a716-446655440000"
  @uuid_b "550e8400-e29b-41d4-a716-446655440001"

  setup_all do
    if direct_connect?() do
      previous = Application.get_env(:ash_scylla, AshScylla.SearchStatsIntegrationTest.StatsRepo)

      Application.put_env(:ash_scylla, AshScylla.SearchStatsIntegrationTest.StatsRepo,
        nodes: scylla_nodes(),
        keyspace: test_keyspace(),
        connect_timeout: 15_000
      )

      on_exit(fn ->
        Application.put_env(
          :ash_scylla,
          AshScylla.SearchStatsIntegrationTest.StatsRepo,
          previous || []
        )
      end)

      case AshScylla.Connection.start_link(
             name: AshScylla.SearchStatsIntegrationTest.StatsRepo,
             nodes: scylla_nodes(),
             keyspace: test_keyspace(),
             connect_timeout: 15_000
           ) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end

      on_exit(fn -> AshScylla.Connection.stop(AshScylla.SearchStatsIntegrationTest.StatsRepo) end)

      :ok
    else
      :ok
    end
  end

  defp repo, do: AshScylla.SearchStatsIntegrationTest.StatsRepo

  setup do
    if direct_connect?() do
      {:ok, _} =
        repo().query(
          "CREATE KEYSPACE IF NOT EXISTS #{test_keyspace()} " <>
            "WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}",
          [],
          consistency: :quorum
        )

      Storage.create_tables(repo(), test_keyspace())

      on_exit(fn ->
        repo().query("DROP KEYSPACE IF EXISTS #{test_keyspace()}", [], consistency: :quorum)
      end)

      :ok
    else
      :ok
    end
  end

  defp counter(scope, key) do
    {:ok, %{rows: rows}} =
      repo().query_all(
        "SELECT count FROM #{test_keyspace()}.\"search_doc_stats\" WHERE scope = ? AND key = ?",
        [scope, key]
      )

    case rows do
      [[count]] when is_integer(count) -> count
      _ -> 0
    end
  end

  test "indexing a document produces consistent stats" do
    if direct_connect?() do
      assert Indexer.index(repo(), test_keyspace(), @uuid_a, %{
               title: "elixir elixir phoenix",
               body: "elixir guide"
             }) == :ok

      assert counter("global", "total_docs") == 1
      assert counter("doc", @uuid_a) == 5
      assert counter("term", "elixir") == 1
      assert counter("term", "phoenix") == 1
      assert counter("term", "guid") == 1
    else
      Logger.warning("No ScyllaDB connection available — skipping test")
      :ok
    end
  end

  test "update keeps statistics consistent" do
    if direct_connect?() do
      :ok =
        Indexer.index(repo(), test_keyspace(), @uuid_a, %{title: "elixir elixir", body: "phoenix"})

      # body rewritten: phoenix disappears, guide appears.
      :ok = Indexer.update(repo(), test_keyspace(), @uuid_a, %{body: "guide"})

      assert counter("global", "total_docs") == 1
      assert counter("doc", @uuid_a) == 3
      assert counter("term", "elixir") == 1
      assert counter("term", "phoenix") == 0
      assert counter("term", "guid") == 1
    else
      Logger.warning("No ScyllaDB connection available — skipping test")
      :ok
    end
  end

  test "delete decrements statistics" do
    if direct_connect?() do
      :ok = Indexer.index(repo(), test_keyspace(), @uuid_a, %{title: "elixir guide"})
      :ok = Indexer.index(repo(), test_keyspace(), @uuid_b, %{title: "elixir"})

      assert counter("global", "total_docs") == 2
      assert counter("term", "elixir") == 2

      :ok = Indexer.delete(repo(), test_keyspace(), @uuid_a)

      assert counter("global", "total_docs") == 1
      assert counter("doc", @uuid_a) == 0
      assert counter("term", "elixir") == 1
      assert counter("term", "guid") == 0
    else
      Logger.warning("No ScyllaDB connection available — skipping test")
      :ok
    end
  end

  test "stats read helpers round-trip through the index" do
    if direct_connect?() do
      :ok = Indexer.index(repo(), test_keyspace(), @uuid_a, %{title: "elixir guide"})
      :ok = Indexer.index(repo(), test_keyspace(), @uuid_b, %{title: "elixir"})

      assert Storage.fetch_doc_freqs(repo(), test_keyspace(), ["elixir", "guid", "absent"]) ==
               {:ok, %{"elixir" => 2, "guid" => 1}}

      assert Storage.fetch_total_docs(repo(), test_keyspace()) == {:ok, 2}

      assert Storage.fetch_doc_lengths(repo(), test_keyspace(), [@uuid_a, @uuid_b, "missing"]) ==
               {:ok, %{@uuid_a => 2, @uuid_b => 1}}
    else
      Logger.warning("No ScyllaDB connection available — skipping test")
      :ok
    end
  end
end
