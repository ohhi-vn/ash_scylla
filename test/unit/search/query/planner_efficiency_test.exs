defmodule AshScylla.Search.Query.PlannerEfficiencyTest do
  @moduledoc """
  Completeness and bounded-concurrency tests for planner posting fetches.
  """

  use ExUnit.Case, async: false

  alias AshScylla.Search.Query.Parser
  alias AshScylla.Search.Query.Planner

  @recorder_key {__MODULE__, :recorder}
  @counter_key {__MODULE__, :counter}

  # In-memory index for rarest-first candidate intersection:
  # "rare" covers doc-1..doc-600, "common" covers doc-1..doc-700.
  defmodule CandidateRepo do
    @moduledoc false

    defp notify(message) do
      key = {AshScylla.Search.Query.PlannerEfficiencyTest, :recorder}

      case :persistent_term.get(key, nil) do
        pid when is_pid(pid) -> send(pid, message)
        nil -> :ok
      end
    end

    def query_all(cql, params, _opts) do
      cond do
        cql =~ "search_doc_stats" ->
          [scope | keys] = params
          rows = if scope == "term", do: Enum.map(keys, &[&1, df(&1)]), else: []
          {:ok, %{rows: rows}}

        cql =~ "post_id IN" ->
          [term | candidates] = params
          notify({:candidate_query, term, length(candidates)})

          ids =
            candidates
            |> Enum.map(fn
              {"uuid", id} -> id
              id -> id
            end)
            |> MapSet.new()

          {:ok, %{rows: Enum.filter(rows_for(term), fn [id, _tf] -> MapSet.member?(ids, id) end)}}

        true ->
          [term] = params
          {:ok, %{rows: rows_for(term)}}
      end
    end

    defp df("rare"), do: 600
    defp df("common"), do: 700
    defp df(_term), do: 0

    defp rows_for("rare"), do: Enum.map(1..600, &["doc-#{&1}", 1])
    defp rows_for("common"), do: Enum.map(1..700, &["doc-#{&1}", 1])
    defp rows_for(_term), do: []
  end

  # Candidate-restricted fetches are rejected; unrestricted fetches succeed.
  defmodule CandidateRejectingRepo do
    @moduledoc false

    def query_all(cql, params, _opts) do
      cond do
        cql =~ "search_doc_stats" ->
          [scope | keys] = params
          rows = if scope == "term", do: Enum.map(keys, &[&1, 2]), else: []
          {:ok, %{rows: rows}}

        cql =~ "post_id IN" ->
          {:error, :candidate_rejected}

        true ->
          [term] = params
          {:ok, %{rows: rows_for(term)}}
      end
    end

    defp rows_for("rare"), do: [["doc-1", 1], ["doc-2", 1]]
    defp rows_for("common"), do: [["doc-1", 1], ["doc-2", 1], ["doc-3", 1]]
    defp rows_for(_term), do: []
  end

  # Records the maximum number of simultaneously in-flight queries.
  defmodule ConcurrencyRepo do
    @moduledoc false

    def query_all(_cql, params, _opts) do
      agent =
        :persistent_term.get({AshScylla.Search.Query.PlannerEfficiencyTest, :counter})

      Agent.update(agent, fn s ->
        %{s | inflight: s.inflight + 1, max: max(s.max, s.inflight + 1)}
      end)

      Process.sleep(25)
      Agent.update(agent, fn s -> %{s | inflight: s.inflight - 1} end)

      case params do
        ["term", _key] -> {:error, :stats_unavailable}
        ["global" | _] -> {:error, :stats_unavailable}
        [_term, {"smallint", shard}] -> {:ok, %{rows: [["doc-#{shard}", 1]]}}
        [_term] -> {:ok, %{rows: Enum.map(0..15, &["doc-#{&1}", 1])}}
      end
    end
  end

  # Tracks in-flight candidate-chunk queries while serving more chunks than
  # the concurrency bound.
  defmodule ChunkConcurrencyRepo do
    @moduledoc false

    def query_all(cql, params, _opts) do
      cond do
        cql =~ "search_doc_stats" ->
          [scope | keys] = params
          rows = if scope == "term", do: Enum.map(keys, &[&1, df(&1)]), else: []
          {:ok, %{rows: rows}}

        cql =~ "post_id IN" ->
          agent =
            :persistent_term.get({AshScylla.Search.Query.PlannerEfficiencyTest, :counter})

          Agent.update(agent, fn s ->
            %{s | inflight: s.inflight + 1, max: max(s.max, s.inflight + 1)}
          end)

          Process.sleep(25)
          Agent.update(agent, fn s -> %{s | inflight: s.inflight - 1} end)

          [term | candidates] = params

          ids =
            candidates
            |> Enum.map(fn
              {"uuid", id} -> id
              id -> id
            end)
            |> MapSet.new()

          {:ok, %{rows: Enum.filter(rows_for(term), fn [id, _tf] -> MapSet.member?(ids, id) end)}}

        true ->
          [term] = params
          {:ok, %{rows: rows_for(term)}}
      end
    end

    defp df("rare"), do: 4_500
    defp df("common"), do: 5_000
    defp df(_term), do: 0

    defp rows_for("rare"), do: Enum.map(1..4_500, &["doc-#{&1}", 1])
    defp rows_for("common"), do: Enum.map(1..5_000, &["doc-#{&1}", 1])
    defp rows_for(_term), do: []
  end

  # Records in-flight fetches for a phrase fetch (tokens + bigrams).
  defmodule PhraseConcurrencyRepo do
    @moduledoc false

    def query_all(_cql, [_term], _opts) do
      agent =
        :persistent_term.get({AshScylla.Search.Query.PlannerEfficiencyTest, :counter})

      Agent.update(agent, fn s ->
        %{s | inflight: s.inflight + 1, max: max(s.max, s.inflight + 1)}
      end)

      Process.sleep(25)
      Agent.update(agent, fn s -> %{s | inflight: s.inflight - 1} end)

      {:ok, %{rows: [["doc-1", 1]]}}
    end
  end

  defmodule PreparedPagedRepo do
    @moduledoc false

    def prepare(_cql, _opts), do: {:ok, %Xandra.Prepared{}}

    def query(%Xandra.Prepared{}, [_term], opts) do
      case Keyword.get(opts, :paging_state) do
        nil ->
          {:ok,
           %Xandra.Page{
             content: [["doc-1", 1], ["doc-2", 1]],
             paging_state: :page2
           }}

        :page2 ->
          {:ok, %Xandra.Page{content: [["doc-3", 1]], paging_state: :page3}}

        :page3 ->
          {:ok, %Xandra.Page{content: [["doc-4", 1]], paging_state: nil}}
      end
    end

    def query(cql, [_term]) when is_binary(cql), do: {:ok, %{rows: []}}
  end

  # Every phrase term is served over two prepared pages.
  defmodule PreparedPhraseRepo do
    @moduledoc false

    def prepare(_cql, _opts), do: {:ok, %Xandra.Prepared{}}

    def query(%Xandra.Prepared{}, [term], opts) do
      all = rows_for(term)

      case Keyword.get(opts, :paging_state) do
        nil -> {:ok, %Xandra.Page{content: Enum.take(all, 1), paging_state: :page2}}
        :page2 -> {:ok, %Xandra.Page{content: Enum.drop(all, 1), paging_state: nil}}
      end
    end

    def query(cql, [_term]) when is_binary(cql), do: {:ok, %{rows: []}}

    defp rows_for("phoenix"), do: [["doc-1", 1], ["doc-2", 1]]
    defp rows_for("framework"), do: [["doc-1", 1], ["doc-2", 1]]
    defp rows_for("phoenix" <> _bigram), do: [["doc-1", 1], ["doc-2", 1]]
    defp rows_for(_term), do: []
  end

  defmodule PreparedFailingRepo do
    @moduledoc false

    def prepare(_cql, _opts), do: {:ok, %Xandra.Prepared{}}

    def query(%Xandra.Prepared{}, [_term], opts) do
      case Keyword.get(opts, :paging_state) do
        nil ->
          {:ok, %Xandra.Page{content: [["doc-1", 1]], paging_state: :page2}}

        :page2 ->
          {:error, :boom_page2}
      end
    end

    def query(cql, [_term]) when is_binary(cql), do: {:ok, %{rows: []}}
  end

  setup do
    :persistent_term.put(@recorder_key, self())

    on_exit(fn ->
      :persistent_term.erase(@recorder_key)
      :persistent_term.erase(@counter_key)
    end)

    :ok
  end

  describe "candidate-restricted fetches" do
    test "cover every candidate chunk" do
      {:ok, ast} = Parser.parse("rare common")

      assert {:ok, results} =
               Planner.plan(CandidateRepo, "ks", ast, num_shards: 3)

      assert map_size(results) == 600
      assert results["doc-600"] == [{"common", 1}, {"rare", 1}]
      refute Map.has_key?(results, "doc-601")

      assert_received {:candidate_query, "common", 500}
      assert_received {:candidate_query, "common", 100}
    end

    test "fall back to unrestricted fetch when candidate fetch is rejected" do
      {:ok, ast} = Parser.parse("rare common")

      assert {:ok, results} =
               Planner.plan(CandidateRejectingRepo, "ks", ast, num_shards: 3)

      assert results == %{
               "doc-1" => [{"common", 1}, {"rare", 1}],
               "doc-2" => [{"common", 1}, {"rare", 1}]
             }
    end
  end

  describe "bounded concurrency" do
    test "fan-out shard fetches stay within the concurrency bound and complete" do
      {:ok, agent} = Agent.start_link(fn -> %{inflight: 0, max: 0} end)
      :persistent_term.put(@counter_key, agent)
      {:ok, ast} = Parser.parse("phoenix")

      assert {:ok, results} =
               Planner.plan(ConcurrencyRepo, "ks", ast,
                 num_shards: 16,
                 fetch_strategy: :fan_out
               )

      assert map_size(results) == 16

      state = Agent.get(agent, & &1)
      assert state.max <= 8
      assert state.max >= 2
    end

    test "phrase fetches stay within the concurrency bound and complete" do
      {:ok, agent} = Agent.start_link(fn -> %{inflight: 0, max: 0} end)
      :persistent_term.put(@counter_key, agent)

      words = Enum.map_join(1..12, " ", &"word#{&1}")
      {:ok, ast} = Parser.parse(~s("#{words}"))

      assert {:ok, results} = Planner.plan(PhraseConcurrencyRepo, "ks", ast, num_shards: 1)

      # 12 tokens + 11 bigrams = 23 fetches, all merged into one document.
      assert [{"doc-1", scores}] = Map.to_list(results)
      assert length(scores) == 23

      state = Agent.get(agent, & &1)
      assert state.max <= 8
      assert state.max >= 2
    end

    test "candidate chunk fetches stay within the concurrency bound" do
      {:ok, agent} = Agent.start_link(fn -> %{inflight: 0, max: 0} end)
      :persistent_term.put(@counter_key, agent)
      {:ok, ast} = Parser.parse("rare common")

      assert {:ok, results} = Planner.plan(ChunkConcurrencyRepo, "ks", ast, num_shards: 3)

      assert map_size(results) == 4_500

      state = Agent.get(agent, & &1)
      assert state.max <= 8
      assert state.max >= 2
    end
  end

  describe "prepared posting fetches" do
    setup do
      start_supervised!(AshScylla.PreparedStatementCache)

      on_exit(fn ->
        if Process.whereis(AshScylla.PreparedStatementCache),
          do: AshScylla.PreparedStatementCache.clear()
      end)

      :ok
    end

    test "follow every prepared page" do
      {:ok, ast} = Parser.parse("phoenix")

      assert {:ok, results} = Planner.plan(PreparedPagedRepo, "ks", ast, num_shards: 1)

      assert results == %{
               "doc-1" => [{"phoenix", 1}],
               "doc-2" => [{"phoenix", 1}],
               "doc-3" => [{"phoenix", 1}],
               "doc-4" => [{"phoenix", 1}]
             }
    end

    test "phrase fetches follow every prepared page" do
      {:ok, ast} = Parser.parse(~s("phoenix framework"))

      assert {:ok, results} = Planner.plan(PreparedPhraseRepo, "ks", ast, num_shards: 1)

      bigram = "phoenix" <> <<0x1F>> <> "framework"

      assert results == %{
               "doc-1" => [{"framework", 1}, {"phoenix", 1}, {bigram, 1}],
               "doc-2" => [{"framework", 1}, {"phoenix", 1}, {bigram, 1}]
             }
    end

    test "prepared page failure returns an error instead of partial results" do
      {:ok, ast} = Parser.parse("phoenix")

      assert {:error, :boom_page2} =
               Planner.plan(PreparedFailingRepo, "ks", ast, num_shards: 1)
    end
  end
end
