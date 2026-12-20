defmodule AshScylla.PreparedStatementCache.BranchesTest do
  @moduledoc """
  Branch-coverage tests for `AshScylla.PreparedStatementCache`.

  Covers the paths around a missing/dead cache process, stale ETS references,
  repo keyspace resolution, and the cleanup/eviction helpers.
  """

  use ExUnit.Case, async: false

  alias AshScylla.PreparedStatementCache

  defmodule MockRepo do
    @moduledoc false

    def prepare(cql, _opts), do: {:ok, {:prepared, cql}}
  end

  defmodule KeyspaceRepo do
    @moduledoc false

    def prepare(cql, _opts), do: {:ok, {:prepared, cql}}
    def keyspace, do: "branch_keyspace"
  end

  setup do
    stop_default_cache()
    start_default_cache()
    PreparedStatementCache.clear()
    :ok
  end

  describe "start_link/0" do
    test "starts the cache under the default local name" do
      stop_default_cache()

      try do
        assert {:ok, pid} = PreparedStatementCache.start_link()
        assert Process.whereis(PreparedStatementCache) == pid
        assert :global.whereis_name(PreparedStatementCache) == :undefined
      after
        stop_default_cache()
        start_default_cache()
      end
    end
  end

  describe "table/0" do
    test "returns nil when no cache process is registered" do
      stop_default_cache()

      try do
        assert PreparedStatementCache.table() == nil
      after
        start_default_cache()
      end
    end

    test "returns nil when the registered process dies while answering" do
      stop_default_cache()
      parent = self()

      fake =
        spawn(fn ->
          Process.register(self(), PreparedStatementCache)
          send(parent, :registered)

          receive do
            {:"$gen_call", _from, :get_table} -> exit(:simulated_crash)
          end
        end)

      assert_receive :registered

      try do
        assert Process.alive?(fake)
        assert PreparedStatementCache.table() == nil
      after
        if Process.alive?(fake), do: Process.exit(fake, :kill)
        start_default_cache()
      end
    end
  end

  describe "prepare/3 without a cache process" do
    test "exits through the global server name when no local cache is registered" do
      stop_default_cache()
      :persistent_term.erase({PreparedStatementCache, :table})

      try do
        assert {:noproc, _} =
                 catch_exit(PreparedStatementCache.prepare(MockRepo, "SELECT 1"))
      after
        start_default_cache()
      end
    end
  end

  describe "prepare/3 with a stale ETS reference" do
    test "treats an invalid persistent-term table as a cache miss" do
      key = {PreparedStatementCache, :table}
      original = :persistent_term.get(key, nil)
      :persistent_term.put(key, :not_a_table)

      try do
        assert {:ok, {:prepared, "SELECT stale"}} =
                 PreparedStatementCache.prepare(MockRepo, "SELECT stale")
      after
        if original == nil do
          :persistent_term.erase(key)
        else
          :persistent_term.put(key, original)
        end
      end
    end
  end

  describe "prepare/3 keyspace resolution" do
    test "uses the repo keyspace when the options carry none" do
      cql = "SELECT * FROM branch_keyspace_table WHERE id = ?"

      assert {:ok, _stmt} = PreparedStatementCache.prepare(KeyspaceRepo, cql)

      {:ok, tid} = PreparedStatementCache.table()
      assert :ets.lookup(tid, {KeyspaceRepo, cql, "branch_keyspace", []}) != []
    end
  end

  describe "cleanup" do
    test "evicts entries when the cache exceeds the maximum size" do
      tid = :ets.new(:branch_cleanup_cache, [:set, :public])

      over_limit = PreparedStatementCache.max_cache_size() + 10

      for i <- 1..over_limit do
        :ets.insert(tid, {{i, "SELECT #{i}"}, i})
      end

      assert {:noreply, %{table: ^tid}} =
               PreparedStatementCache.handle_info(:cleanup, %{table: tid})

      assert :ets.info(tid, :size) ==
               over_limit - div(over_limit - PreparedStatementCache.max_cache_size(), 2)
    end
  end

  describe "evict_oldest/2" do
    test "returns :ok without evicting when the table is empty" do
      tid = :ets.new(:branch_evict_empty, [:set, :public])

      assert PreparedStatementCache.evict_oldest(tid, 1) == :ok
      assert :ets.info(tid, :size) == 0
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp stop_default_cache do
    Process.whereis(PreparedStatementCache) |> stop_registered()
    :global.whereis_name(PreparedStatementCache) |> stop_registered()
  end

  defp stop_registered(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid)
      catch
        # The cache started by a previous test is linked to that test process,
        # which ExUnit terminates with :shutdown; tolerate it already dying.
        :exit, _ -> :ok
      end
    else
      :ok
    end
  end

  defp stop_registered(_), do: :ok

  defp start_default_cache do
    case PreparedStatementCache.start_link([]) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end
end
