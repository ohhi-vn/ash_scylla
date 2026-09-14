defmodule AshScylla.Search.Query.PlannerFanOutTest do
  @moduledoc "Equivalence tests for the fan-out fetch strategy."
  use ExUnit.Case, async: true

  alias AshScylla.Search.Query.Parser
  alias AshScylla.Search.Query.Planner

  # Serves postings per (term, shard) — the same in-memory index both
  # strategies read, just via different CQL shapes.
  defmodule ShardedRepo do
    @postings %{
      "phoenix" => [0, 1],
      "elixir" => [1],
      "framework" => [0]
    }

    # (term, shard) -> post_ids with tf
    @data %{
      {"phoenix", 0} => [["p1", 2]],
      {"phoenix", 1} => [["p2", 3]],
      {"elixir", 1} => [["p2", 3], ["p3", 1]],
      {"framework", 0} => [["p2", 2]]
    }

    @doc false
    def rows(term, shard), do: Map.get(@data, {term, shard}, [])

    def query_all(cql, params, _opts) do
      case params do
        # stats lookup: [scope, key] — doc frequency = postings across shards
        [scope, key] when scope == "term" and is_binary(key) ->
          {:ok, %{rows: [[df(key)]]}}

        # global stats row
        ["global" | _] ->
          {:ok, %{rows: []}}

        # candidate lookup: [term, {"uuid", bin}, ...] — return the term's
        # full rows (superset); the planner intersects BEAM-side anyway.
        [term | uuid_params] when is_binary(term) and is_tuple(hd(uuid_params)) ->
          rows = Enum.flat_map(0..2, &rows(term, &1))
          {:ok, %{rows: rows}}

        [term] ->
          assert cql =~ "shard IN ("

          rows = Enum.flat_map(0..2, &rows(term, &1))
          {:ok, %{rows: rows}}

        [term, shard] when is_integer(shard) ->
          assert cql =~ "shard = ?"
          {:ok, %{rows: rows(term, shard)}}
      end
    end

    defp df(term) do
      Enum.flat_map(0..2, &rows(term, &1)) |> length()
    end
  end

  defmodule FailingRepo do
    def query_all(_cql, _params, _opts), do: {:error, :boom}
  end

  test "fan_out and multi_partition return identical results" do
    for query <- ["phoenix", "phoenix elixir", "phoenix OR elixir", "phoenix NOT elixir"] do
      {:ok, ast} = Parser.parse(query)

      {:ok, multi} =
        Planner.plan(ShardedRepo, "ks", ast, num_shards: 3, fetch_strategy: :multi_partition)

      {:ok, fan} =
        Planner.plan(ShardedRepo, "ks", ast, num_shards: 3, fetch_strategy: :fan_out)

      assert multi == fan,
             "strategies must be equivalent for query: #{inspect(query)}"
    end
  end

  test "fan_out fetches every shard as a point query" do
    {:ok, ast} = Parser.parse("phoenix")

    assert {:ok, _} =
             Planner.plan(ShardedRepo, "ks", ast, num_shards: 3, fetch_strategy: :fan_out)
  end

  test "fan_out errors propagate" do
    {:ok, ast} = Parser.parse("phoenix")

    assert {:error, :boom} =
             Planner.plan(FailingRepo, "ks", ast, num_shards: 3, fetch_strategy: :fan_out)
  end

  test "invalid strategy is rejected" do
    {:ok, ast} = Parser.parse("phoenix")

    assert {:error, :invalid_fetch_strategy} =
             Planner.plan(ShardedRepo, "ks", ast, num_shards: 3, fetch_strategy: :bogus)
  end
end
