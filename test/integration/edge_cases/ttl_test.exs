defmodule AshScylla.EdgeCases.TtlTest do
  @moduledoc """
  The time-to-live a resource declares.

  A row written under a declared time-to-live expires when the time-to-live
  elapses, and an update of a row that already has one gives it a fresh
  time-to-live.
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias AshScylla.TtlResource

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_ttl_test"
  @table "ttl_items"
  @ttl 3

  setup do
    conn = connect()

    if conn do
      Xandra.execute(
        conn,
        "CREATE KEYSPACE IF NOT EXISTS #{@keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
      )

      Xandra.execute(conn, "DROP TABLE IF EXISTS #{@keyspace}.#{@table}")

      Xandra.execute(
        conn,
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (id UUID, name TEXT, PRIMARY KEY (id))"
      )

      Xandra.execute(conn, "TRUNCATE #{@keyspace}.#{@table}")
    end

    started_repo = start_test_repo()

    on_exit(fn ->
      # The connection may already be gone — stopping it is best effort.
      if is_pid(conn) and Process.alive?(conn) do
        try do
          Xandra.stop(conn)
        catch
          :exit, _reason -> :ok
        rescue
          _error -> :ok
        end
      end

      if started_repo and Process.whereis(AshScylla.TestRepo) do
        try do
          AshScylla.Connection.stop(AshScylla.TestRepo)
        catch
          :exit, _reason -> :ok
        rescue
          _error -> :ok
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

  defp create(id, name) do
    TtlResource
    |> Ash.Changeset.for_create(:create, %{id: id, name: name})
    |> Ash.create()
  end

  defp read(id) do
    TtlResource
    |> Ash.Query.for_read(:read, %{})
    |> Ash.Query.filter(id: id)
    |> Ash.read!()
  end

  describe "a row written under a declared time-to-live" do
    test "is there while the time-to-live has not elapsed" do
      id = Ash.UUID.generate()

      assert {:ok, _record} = create(id, "row")

      assert [record] = read(id)
      assert record.name == "row"
    end

    test "is gone once the time-to-live has elapsed" do
      id = Ash.UUID.generate()

      assert {:ok, _record} = create(id, "row")

      # The declared time-to-live is three seconds.
      Process.sleep((@ttl + 1) * 1_000)

      assert read(id) == []
    end
  end

  describe "an update of a row that already has a time-to-live" do
    test "gives the row a fresh time-to-live" do
      id = Ash.UUID.generate()

      assert {:ok, _record} = create(id, "row")

      # Two seconds into the row's three-second life, the row is updated:
      # the update gives it a fresh time-to-live.
      Process.sleep(2_000)

      [record] = read(id)

      assert {:ok, _updated} =
               record
               |> Ash.Changeset.for_update(:update, %{name: "updated"})
               |> Ash.update()

      # The row is still there shortly after the update...
      assert [record] = read(id)
      assert record.name == "updated"

      # ...but it is gone once the *fresh* time-to-live has elapsed.
      Process.sleep((@ttl + 1) * 1_000)

      assert read(id) == []
    end
  end
end
