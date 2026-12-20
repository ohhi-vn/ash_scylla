defmodule AshScylla.Search.Query.PlannerPreparedTest do
  @moduledoc "Tests for prepared-statement posting fetches."
  use ExUnit.Case, async: false

  alias AshScylla.Search.Query.Parser
  alias AshScylla.Search.Query.Planner

  defmodule PreparableRepo do
    # Counts preparations per CQL in persistent_term (prepare/2 runs inside
    # the cache's GenServer process, so messaging the test process is racy).
    def prepare(cql, _opts) do
      ensure_counts_table()
      :ets.update_counter(:planner_prepared_counts, cql, 1, {cql, 0})
      {:ok, %Xandra.Prepared{}}
    end

    defp ensure_counts_table do
      if :ets.info(:planner_prepared_counts) == :undefined do
        :ets.new(:planner_prepared_counts, [:set, :named_table, :public])
      end

      :ok
    end

    def query(%Xandra.Prepared{}, [term], opts) do
      case Keyword.get(opts, :paging_state) do
        nil ->
          send(self(), {:executed_prepared, term})
          {:ok, %Xandra.Page{content: [[term <> "-1", 2]], paging_state: :continuation}}

        :continuation ->
          send(self(), {:executed_prepared_page2, term})
          {:ok, %Xandra.Page{content: [[term <> "-2", 1]], paging_state: nil}}
      end
    end

    # Plain (unprepared) fallback execution.
    def query(cql, [_term]) when is_binary(cql) do
      send(self(), {:executed_unprepared, cql})
      {:ok, %{rows: []}}
    end
  end

  defmodule NonPreparableRepo do
    def query_all(cql, _params, _opts) do
      send(self(), {:executed_unprepared, cql})
      {:ok, %{rows: []}}
    end
  end

  defmodule MapResultPreparableRepo do
    def prepare(_cql, _opts), do: {:ok, %Xandra.Prepared{}}
    def query(%Xandra.Prepared{}, _params, _opts), do: {:ok, %{rows: [["p1", 2]]}}
  end

  setup do
    start_supervised!(AshScylla.PreparedStatementCache)

    on_exit(fn ->
      if Process.whereis(AshScylla.PreparedStatementCache),
        do: AshScylla.PreparedStatementCache.clear()
    end)

    :ok
  end

  test "posting fetches execute as prepared statements with page following" do
    {:ok, ast} = Parser.parse("phoenix")

    assert {:ok, %{}} = Planner.plan(PreparableRepo, "ks", ast, num_shards: 1)

    assert_received {:executed_prepared, "phoenix"}
    assert_received {:executed_prepared_page2, "phoenix"}
  end

  test "one distinct CQL is prepared exactly once (cache hit on reuse)" do
    {:ok, ast} = Parser.parse("phoenix AND framework")

    assert {:ok, _results} = Planner.plan(PreparableRepo, "ks", ast, num_shards: 1)

    counts = :ets.tab2list(:planner_prepared_counts)

    assert length(counts) == 1, "each distinct CQL must be prepared exactly once"
  end

  test "falls back to unprepared execution when the repo cannot prepare" do
    {:ok, ast} = Parser.parse("phoenix")

    assert {:ok, %{}} = Planner.plan(NonPreparableRepo, "ks", ast, num_shards: 1)

    assert drain_cql()
           |> Enum.any?(&String.contains?(&1, "search_post_terms")),
           "posting fetch must be executed unprepared"
  end

  test "a prepared fetch returning a plain map result is normalized" do
    {:ok, ast} = Parser.parse("phoenix")

    assert Planner.plan(MapResultPreparableRepo, "ks", ast, num_shards: 1) ==
             {:ok, %{"p1" => [{"phoenix", 2}]}}
  end

  defp drain_cql(acc \\ []) do
    receive do
      {:executed_unprepared, cql} -> drain_cql([cql | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
