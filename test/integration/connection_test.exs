defmodule AshScylla.ConnectionTest do
  @moduledoc """
  Tests for AshScylla.Connection — covers edge cases around
  lazy keyspace handling, connection lifecycle, error paths,
  and cluster mode selection logic (single-node vs Xandra.Cluster).

  NOTE: These tests require a running ScyllaDB instance at 127.0.0.1:9042.
  They are tagged :integration and excluded from default test runs.

  The database-free helpers (`build_xandra_opts/2` and `typed_params/1`) are
  covered by `test/unit/connection/connection_options_test.exs`, which runs in
  the default test suite.
  """
  use ExUnit.Case, async: false
  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached. The
  # reason is evaluated when this module is loaded, which is after
  # `test/test_helper.exs` has run, so the reachability probe is already
  # memoised.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()
  alias AshScylla.Connection

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp unique_name do
    Module.concat(__MODULE__, :"Conn_#{System.unique_integer([:positive])}")
  end

  defp start_conn(opts) do
    name = unique_name()
    full_opts = Keyword.put(opts, :name, name)
    {:ok, _pid} = Connection.start_link(full_opts)
    on_exit(fn -> Connection.stop(name) end)
    name
  end

  # ── start_link / child_spec ────────────────────────────────────────────────

  describe "start_link/1" do
    test "starts with nodes and keyspace options" do
      name = start_conn(nodes: ["127.0.0.1:9042"], keyspace: "test_keyspace")

      assert %Connection{conn: conn, keyspace: "test_keyspace", nodes: ["127.0.0.1:9042"]} =
               Connection.get_conn(name)

      assert is_pid(conn)
    end

    test "starts without keyspace" do
      name = start_conn(nodes: ["127.0.0.1:9042"])
      conn = Connection.get_conn(name)
      assert conn.keyspace == nil
      assert conn.keyspace_used == true
    end

    test "child_spec produces valid spec" do
      spec = Connection.child_spec(name: MyTestConn, nodes: ["127.0.0.1:9042"])
      assert spec.id == MyTestConn

      assert spec.start ==
               {Connection, :start_link, [[name: MyTestConn, nodes: ["127.0.0.1:9042"]]]}

      assert spec.type == :worker
      assert spec.restart == :permanent
    end
  end

  # ── get_conn ───────────────────────────────────────────────────────────────

  describe "get_conn/1" do
    test "returns nil for unregistered name" do
      assert Connection.get_conn(:nonexistent_conn) == nil
    end

    test "returns nil for non-atom argument" do
      assert Connection.get_conn("string") == nil
      assert Connection.get_conn(%{}) == nil
    end

    test "returns connection struct for registered name" do
      name = start_conn(nodes: ["127.0.0.1:9042"])
      conn = Connection.get_conn(name)
      assert %Connection{conn: conn_pid} = conn
      assert is_pid(conn_pid)
    end
  end

  # ── query ──────────────────────────────────────────────────────────────────

  describe "query/4" do
    test "returns {:error, :not_connected} for unregistered name" do
      assert {:error, :not_connected} = Connection.query(:nonexistent, "SELECT 1", [])
    end
  end

  describe "query!/4" do
    test "raises for unregistered name" do
      assert_raise RuntimeError, ~r/No AshScylla connection found/, fn ->
        Connection.query!(:nonexistent, "SELECT 1", [])
      end
    end
  end

  # ── prepare ────────────────────────────────────────────────────────────────

  describe "prepare/3" do
    test "returns {:error, :not_connected} for unregistered name" do
      assert {:error, :not_connected} = Connection.prepare(:nonexistent, "SELECT 1")
    end
  end

  describe "prepare!/3" do
    test "raises for unregistered name" do
      assert_raise RuntimeError, ~r/No AshScylla connection found/, fn ->
        Connection.prepare!(:nonexistent, "SELECT 1")
      end
    end
  end

  # ── stop ───────────────────────────────────────────────────────────────────

  describe "stop/1" do
    test "returns :ok for unregistered name (idempotent)" do
      assert Connection.stop(:nonexistent) == :ok
    end

    test "stops a running connection" do
      name = start_conn(nodes: ["127.0.0.1:9042"])
      assert Connection.stop(name) == :ok
      assert Connection.get_conn(name) == nil
    end
  end

  # ── ensure_keyspace! ───────────────────────────────────────────────────────

  describe "ensure_keyspace!/2" do
    test "is no-op when keyspace is nil" do
      name = start_conn(nodes: ["127.0.0.1:9042"])
      conn = Connection.get_conn(name)
      assert Connection.ensure_keyspace!(conn, name) == conn
    end

    test "is no-op when keyspace_used is already true" do
      name = start_conn(nodes: ["127.0.0.1:9042"], keyspace: "test_keyspace")
      conn = Connection.get_conn(name)

      if conn.keyspace_used do
        assert Connection.ensure_keyspace!(conn, name) == conn
      end
    end
  end

  # ── set_keyspace ───────────────────────────────────────────────────────────

  describe "set_keyspace/2" do
    test "exits when connection does not exist" do
      assert catch_exit(Connection.set_keyspace(:nonexistent, "some_keyspace"))
    end
  end

  # ── reconnect_keyspace ─────────────────────────────────────────────────────

  describe "reconnect_keyspace/1" do
    test "returns {:error, :no_keyspace_configured} when keyspace not configured" do
      name = start_conn(nodes: ["127.0.0.1:9042"])
      assert {:error, :no_keyspace_configured} = Connection.reconnect_keyspace(name)
    end

    test "exits when connection does not exist" do
      assert catch_exit(Connection.reconnect_keyspace(:nonexistent))
    end
  end

  # ── cluster mode selection ─────────────────────────────────────────────────

  describe "cluster mode selection" do
    test "single node has cluster? false" do
      name = start_conn(nodes: ["127.0.0.1:9042"])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
      assert conn.nodes == ["127.0.0.1:9042"]
      assert conn.cluster? == false
    end

    @tag :skip
    test "multiple nodes with same port has cluster? true" do
      name = start_conn(nodes: ["127.0.0.1:9042", "127.0.0.1:9042"])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
      assert conn.cluster? == true
    end

    test "multiple nodes with different ports has cluster? false (fallback)" do
      name = start_conn(nodes: ["127.0.0.1:9043", "127.0.0.1:9044", "127.0.0.1:9045"])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)

      assert conn.cluster? == false,
             "Expected cluster? false for mixed-port fallback, got true — " <>
               "this would cause FunctionClauseError when dispatching to Xandra.Cluster " <>
               "for a plain Xandra connection"
    end

    @tag :skip
    test "multiple nodes with tuple format and same port has cluster? true" do
      name = start_conn(nodes: [{"127.0.0.1", 9042}, {"127.0.0.1", 9042}])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
      assert conn.cluster? == true
    end

    test "multiple nodes with tuple format and different ports has cluster? false" do
      name = start_conn(nodes: [{"127.0.0.1", 9043}, {"127.0.0.1", 9044}])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
      assert conn.cluster? == false
    end

    test "single node with tuple format has cluster? false" do
      name = start_conn(nodes: [{"127.0.0.1", 9042}])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
      assert conn.cluster? == false
    end
  end

  # ── parse_node/1 (private function tested via init behavior) ──────────────

  describe "node parsing" do
    test "parses string host:port" do
      name = start_conn(nodes: ["127.0.0.1:9042"])
      conn = Connection.get_conn(name)
      assert conn.nodes == ["127.0.0.1:9042"]
    end

    test "parses tuple {host, port}" do
      name = start_conn(nodes: [{"127.0.0.1", 9042}])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
    end

    test "parses hostname:port string" do
      name = start_conn(nodes: ["scylla.example.com:9042"])
      conn = Connection.get_conn(name)
      assert conn.nodes == ["scylla.example.com:9042"]
    end
  end

  # ── Non-standard port auto-detection ──────────────────────────────────────

  describe "non-standard port handling" do
    @tag :skip
    test "single node with non-standard port" do
      name = start_conn(nodes: ["127.0.0.1:9043"])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
      assert conn.nodes == ["127.0.0.1:9043"]
    end

    @tag :skip
    test "multiple nodes with same non-standard port" do
      name = start_conn(nodes: ["127.0.0.1:9043", "127.0.0.1:9043"])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
    end
  end

  # ── sync_connect option ───────────────────────────────────────────────────

  describe "sync_connect option" do
    test "single node works without sync_connect" do
      name = start_conn(nodes: ["127.0.0.1:9042"])
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
    end

    test "single node works with sync_connect disabled" do
      name = start_conn(nodes: ["127.0.0.1:9042"], sync_connect: false)
      conn = Connection.get_conn(name)
      assert is_pid(conn.conn)
    end
  end
end
