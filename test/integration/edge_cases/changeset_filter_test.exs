defmodule AshScylla.EdgeCases.ChangesetFilterTest do
  @moduledoc """
  Edge cases around a write that is conditional on the record's state.

  A changeset filter — the `optimistic_lock` change, or a filter-based policy
  — is the condition a write is conditional on. It has to be part of the
  statement's WHERE clause: without it the write is applied to the row whether
  or not the condition still holds, which is exactly what an optimistic lock
  is supposed to prevent.
  """

  use ExUnit.Case, async: false

  require Logger

  alias AshScylla.DataLayer

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_lock_test"
  @table "lock_items"

  setup do
    conn = connect()

    if conn do
      Xandra.execute(
        conn,
        "CREATE KEYSPACE IF NOT EXISTS #{@keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
      )

      # The table is dropped first: `CREATE TABLE IF NOT EXISTS` would keep a
      # stale schema from a previous run.
      Xandra.execute(conn, "DROP TABLE IF EXISTS #{@keyspace}.#{@table}")

      Xandra.execute(
        conn,
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (id UUID, version BIGINT, name TEXT, PRIMARY KEY ((id), version))"
      )

      Xandra.execute(conn, "TRUNCATE #{@keyspace}.#{@table}")
    end

    started_repo = start_test_repo()

    on_exit(fn ->
      # The connection may already be gone — stopping it is best effort.
      if is_pid(conn) and Process.alive?(conn) do
        try do
          Xandra.stop(conn)
        rescue
          _error -> :ok
        catch
          :exit, _reason -> :ok
        end
      end

      if started_repo and Process.whereis(AshScylla.TestRepo) do
        # The connection may already be gone — stopping it is best effort.
        try do
          AshScylla.Connection.stop(AshScylla.TestRepo)
        rescue
          _error -> :ok
        catch
          :exit, _reason -> :ok
        end
      end
    end)

    :ok
  end

  defp connect do
    host = System.get_env("SCYLLA_HOST") || "127.0.0.1"

    port =
      case System.get_env("SCYLLA_PORT") do
        nil -> 9042
        value -> String.to_integer(value)
      end

    case Xandra.start_link(nodes: ["#{host}:#{port}"]) do
      {:ok, conn} -> conn
      {:error, _} -> nil
    end
  end

  defp start_test_repo do
    nodes = Application.get_env(:ash_scylla, AshScylla.TestRepo)[:nodes] || ["127.0.0.1:9042"]

    case AshScylla.Connection.start_link(
           name: AshScylla.TestRepo,
           nodes: nodes,
           keyspace: @keyspace,
           connect_timeout: 15_000
         ) do
      {:ok, _pid} -> true
      {:error, {:already_started, _pid}} -> false
      {:error, _reason} -> false
    end
  end

  defp create(conn, id, name) do
    {:ok, uuid_bin} = AshScylla.DataLayer.Types.uuid_string_to_binary(id)

    Xandra.execute!(
      conn,
      "INSERT INTO #{@keyspace}.#{@table} (id, version, name) VALUES (?, ?, ?)",
      [{"uuid", uuid_bin}, {"bigint", 0}, {"text", name}]
    )
  end

  defp fetch(conn, id) do
    {:ok, uuid_bin} = AshScylla.DataLayer.Types.uuid_string_to_binary(id)

    {:ok, %Xandra.Page{content: content}} =
      Xandra.execute(
        conn,
        "SELECT name FROM #{@keyspace}.#{@table} WHERE id = ? AND version = ?",
        [{"uuid", uuid_bin}, {"bigint", 0}]
      )

    case content do
      [[name]] -> name
      _ -> nil
    end
  end

  describe "an update that carries a changeset filter" do
    test "is applied when the condition still holds" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        id = "33333333-3333-3333-3333-333333333333"
        create(conn, id, "before")

        changeset = %Ash.Changeset{
          resource: AshScylla.LockResource,
          attributes: %{name: "after"},
          data: %{id: id, version: 0},
          filter: eq(:version, 0)
        }

        assert {:ok, _record} = DataLayer.update(AshScylla.LockResource, changeset)

        assert fetch(conn, id) == "after"
      end
    end

    test "is rejected when the condition no longer holds" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        id = "44444444-4444-4444-4444-444444444444"
        create(conn, id, "before")

        # The condition names a different row, so it no longer holds.
        changeset = %Ash.Changeset{
          resource: AshScylla.LockResource,
          attributes: %{name: "after"},
          data: %{id: id, version: 0},
          filter: eq(:version, 7)
        }

        assert {:error, error} = DataLayer.update(AshScylla.LockResource, changeset)
        assert error.__struct__ == Ash.Error.Changes.StaleRecord

        # The row is untouched.
        assert fetch(conn, id) == "before"
      end
    end
  end

  describe "a destroy that carries a changeset filter" do
    test "is rejected when the condition no longer holds" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        id = "55555555-5555-5555-5555-555555555555"
        create(conn, id, "before")

        changeset = %Ash.Changeset{
          resource: AshScylla.LockResource,
          attributes: %{id: id},
          data: %{id: id, version: 0},
          filter: eq(:version, 7)
        }

        assert {:error, error} = DataLayer.destroy(AshScylla.LockResource, changeset)
        assert error.__struct__ == Ash.Error.Changes.StaleRecord

        # The row is still there.
        assert fetch(conn, id) == "before"
      end
    end
  end

  describe "a changeset filter on a column a write cannot filter on" do
    test "is rejected with an explicit error" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        id = "66666666-6666-6666-6666-666666666666"
        create(conn, id, "before")

        # `name` is not part of the primary key, and CQL only allows the
        # primary key columns in the WHERE clause of a write.
        changeset = %Ash.Changeset{
          resource: AshScylla.LockResource,
          attributes: %{name: "after"},
          data: %{id: id, version: 0},
          filter: eq(:name, "before")
        }

        assert_raise AshScylla.Error, ~r/only allows the primary key columns/, fn ->
          DataLayer.update(AshScylla.LockResource, changeset)
        end

        # The row is untouched.
        assert fetch(conn, id) == "before"
      end
    end
  end

  # A filter comparing a column with a literal.
  defp eq(attribute, value) do
    %Ash.Query.Operator.Eq{
      left: %Ash.Query.Ref{attribute: attribute},
      right: value,
      operator: :eq
    }
  end
end
