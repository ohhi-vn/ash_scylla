defmodule AshScylla.HeavyScenariosTest do
  @moduledoc """
  Heavy scenarios: behavior at volume rather than at a single edge.

  Each test asserts an invariant that only breaks when many operations run
  together or when a value is much larger than the usual example.
  """

  use ExUnit.Case, async: false

  alias AshScylla.DataLayer.Batch
  alias AshScylla.DataLayer.Pagination
  alias AshScylla.DataLayer.QueryBuilder
  alias AshScylla.Search.Query.Parser
  alias AshScylla.Search.Query.Planner

  @iterations 500

  test "500 concurrent query builds agree with the sequential build" do
    filters = [
      %{operator: :eq, left: %{name: :bucket}, right: %{value: "b1"}},
      %{operator: :gte, left: %{name: :seq}, right: %{value: 10}}
    ]

    expected = QueryBuilder.build_where_clause(filters, MapSet.new(), %{})

    results =
      1..@iterations
      |> Task.async_stream(
        fn _ -> QueryBuilder.build_where_clause(filters, MapSet.new(), %{}) end,
        max_concurrency: 16,
        ordered: false,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert length(results) == @iterations
    assert Enum.all?(results, &(&1 == expected))
  end

  test "500 concurrent pagination token round-trips stay consistent" do
    tokens = for _ <- 1..@iterations, do: :crypto.strong_rand_bytes(16)

    results =
      tokens
      |> Task.async_stream(
        fn token -> token |> Pagination.encode_page_token() |> Pagination.decode_page_token() end,
        max_concurrency: 16,
        ordered: true,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert results == Enum.map(tokens, &{:ok, &1})
  end

  test "a 50-condition AND filter keeps every condition" do
    filters =
      for i <- 1..50 do
        %{operator: :eq, left: %{name: :"col_#{i}"}, right: %{value: i}}
      end

    assert {:ok, {cql, params}} = QueryBuilder.build_where_clause(filters, MapSet.new(), %{})
    assert length(params) == 50
    assert length(String.split(cql, " AND ")) == 50
    for i <- 1..50, do: assert(cql =~ "col_#{i} = ?")
  end

  test "a 50-level nested AND tree translates every leaf" do
    filter =
      Enum.reduce(1..50, %{operator: :eq, left: %{name: :col_0}, right: %{value: 0}}, fn i, acc ->
        %{
          op: :and,
          left: acc,
          right: %{operator: :eq, left: %{name: :"col_#{i}"}, right: %{value: i}}
        }
      end)

    assert {:ok, {cql, params}} = QueryBuilder.build_where_clause([filter], MapSet.new(), %{})
    assert length(params) == 51
    for i <- 0..50, do: assert(cql =~ "col_#{i} = ?")
  end

  test "batch chunking at every boundary loses no statement" do
    for size <- [1, 499, 500, 501, 1000] do
      statements = for i <- 1..size, do: {"INSERT INTO t (id) VALUES (?)", [i]}

      chunks = Batch.chunk_batch(statements)

      assert Enum.flat_map(chunks, & &1) == statements
      assert Enum.all?(chunks, &(length(&1) <= Batch.default_max_statements_per_batch()))
    end
  end

  test "a 1 MB filter value is carried as a parameter and never inlined" do
    value = String.duplicate("x", 1_000_000)

    filters = [%{operator: :eq, left: %{name: :name}, right: %{value: value}}]

    assert {:ok, {cql, params}} = QueryBuilder.build_where_clause(filters, MapSet.new(), %{})
    assert params == [value]
    assert byte_size(cql) < 200
  end

  describe "search fan-out" do
    defmodule BoundedConcurrencyRepo do
      @moduledoc false

      def start, do: Agent.start_link(fn -> %{current: 0, max: 0} end, name: __MODULE__)

      def max_concurrency, do: Agent.get(__MODULE__, & &1.max)

      def query_all(_cql, _params, _opts) do
        Agent.update(__MODULE__, fn state ->
          current = state.current + 1
          %{state | current: current, max: max(state.max, current)}
        end)

        # Give concurrent workers a chance to overlap.
        Process.sleep(2)

        Agent.update(__MODULE__, fn state -> %{state | current: state.current - 1} end)

        {:ok, %{rows: []}}
      end
    end

    setup do
      {:ok, _pid} = BoundedConcurrencyRepo.start()

      on_exit(fn ->
        if Process.whereis(BoundedConcurrencyRepo), do: Agent.stop(BoundedConcurrencyRepo)
      end)

      :ok
    end

    test "fan-out over many shards keeps in-flight fetches bounded" do
      {:ok, ast} = Parser.parse("term")

      assert {:ok, _results} =
               Planner.plan(BoundedConcurrencyRepo, "ks", ast,
                 num_shards: 40,
                 fetch_strategy: :fan_out
               )

      max = BoundedConcurrencyRepo.max_concurrency()
      assert max <= 8, "fan-out must keep at most 8 fetches in flight, saw #{max}"
      assert max > 1, "the test must actually observe concurrent fetches"
    end
  end
end
