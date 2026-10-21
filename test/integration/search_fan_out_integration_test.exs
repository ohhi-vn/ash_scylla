defmodule AshScylla.SearchFanOutIntegrationTest do
  @moduledoc """
  Verifies that the fan-out fetch strategy returns results identical to the
  multi-partition strategy against a real ScyllaDB index.

  Requires a running ScyllaDB instance via SCYLLA_DIRECT. Tagged :integration
  and excluded from default test runs.
  """

  use ExUnit.Case, async: false

  alias AshScylla.Search
  alias AshScylla.Search.{Indexer, Storage}
  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached. The
  # reason is evaluated when this module is loaded, which is after
  # `test/test_helper.exs` has run, so the reachability probe is already
  # memoised.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()
  defmodule FanOutRepo do
    use AshScylla.Repo, otp_app: :ash_scylla
  end

  defp direct_connect?, do: System.get_env("SCYLLA_DIRECT") != nil

  defp scylla_nodes do
    host = System.get_env("SCYLLA_HOST") || "127.0.0.1"
    port = System.get_env("SCYLLA_PORT") || "9042"
    ["#{host}:#{port}"]
  end

  defp test_keyspace, do: "ash_scylla_search_fanout_test"

  setup_all do
    if direct_connect?() do
      previous =
        Application.get_env(:ash_scylla, AshScylla.SearchFanOutIntegrationTest.FanOutRepo)

      Application.put_env(:ash_scylla, AshScylla.SearchFanOutIntegrationTest.FanOutRepo,
        nodes: scylla_nodes(),
        keyspace: test_keyspace(),
        connect_timeout: 15_000
      )

      on_exit(fn ->
        Application.put_env(
          :ash_scylla,
          AshScylla.SearchFanOutIntegrationTest.FanOutRepo,
          previous || []
        )
      end)

      case AshScylla.Connection.start_link(
             name: AshScylla.SearchFanOutIntegrationTest.FanOutRepo,
             nodes: scylla_nodes(),
             keyspace: test_keyspace(),
             connect_timeout: 15_000
           ) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end

      on_exit(fn ->
        AshScylla.Connection.stop(AshScylla.SearchFanOutIntegrationTest.FanOutRepo)
      end)

      :ok
    else
      :ok
    end
  end

  defp repo, do: AshScylla.SearchFanOutIntegrationTest.FanOutRepo

  @doc_id_1 "550e8400-e29b-41d4-a716-446655440000"
  @doc_id_2 "550e8400-e29b-41d4-a716-446655440001"
  @doc_id_3 "550e8400-e29b-41d4-a716-446655440002"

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

      :ok =
        Indexer.index(repo(), test_keyspace(), @doc_id_1, %{
          title: "Elixir Phoenix Framework Guide",
          body: "Phoenix is a web framework built on Elixir."
        })

      :ok =
        Indexer.index(repo(), test_keyspace(), @doc_id_2, %{
          title: "Distributed Systems with Elixir",
          body: "Elixir runs on the BEAM virtual machine."
        })

      :ok =
        Indexer.index(repo(), test_keyspace(), @doc_id_3, %{
          title: "ScyllaDB Performance Tuning",
          body: "ScyllaDB is a distributed NoSQL database."
        })

      on_exit(fn ->
        repo().query("DROP KEYSPACE IF EXISTS #{test_keyspace()}", [], consistency: :quorum)
      end)

      :ok
    else
      :ok
    end
  end

  test "both strategies return identical results on a real index" do
    for query <- [
          "phoenix",
          "phoenix elixir",
          "phoenix OR scylladb",
          "phoenix NOT scylladb",
          ~s("phoenix framework")
        ] do
      {:ok, multi} =
        Search.search(repo(), test_keyspace(), query, fetch_strategy: :multi_partition)

      {:ok, fan} = Search.search(repo(), test_keyspace(), query, fetch_strategy: :fan_out)

      assert multi.entries == fan.entries,
             "strategies must agree for #{inspect(query)}"

      assert multi.total_count == fan.total_count
    end
  end
end
