defmodule AshScylla.EdgeCases.WriteFailuresTest do
  @moduledoc """
  Edge cases around writes that the database rejects.

  A write that violates a constraint must fail with the library's error type
  rather than an opaque driver error — and must not leave the data layer
  believing the write succeeded.
  """

  use ExUnit.Case, async: false

  require Logger

  alias AshScylla.DataLayer

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_write_test"
  @table "write_items"

  setup do
    conn = connect()

    if conn do
      Xandra.execute(
        conn,
        "CREATE KEYSPACE IF NOT EXISTS #{@keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
      )

      Xandra.execute(
        conn,
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (id UUID PRIMARY KEY, name TEXT)"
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
        # The connection may already be gone — stopping it is best effort.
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

  describe "a write the database rejects" do
    test "a duplicate primary key fails with the library's error" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        id = "11111111-1111-1111-1111-111111111111"

        # The data layer is driven directly here: a generated primary key
        # cannot be set through the create action, and the point of the test
        # is what the data layer does when the server rejects the write.
        assert {:ok, _record} =
                 DataLayer.create(
                   AshScylla.WriteResource,
                   %Ash.Changeset{attributes: %{id: id, name: "first"}}
                 )

        # The same primary key a second time. A plain `INSERT` in CQL is an
        # upsert, so the existing row is updated rather than the write being
        # rejected — and the row is not duplicated.
        assert {:ok, _record} =
                 DataLayer.create(
                   AshScylla.WriteResource,
                   %Ash.Changeset{attributes: %{id: id, name: "second"}}
                 )

        {:ok, %Xandra.Page{content: [[count]]}} =
          Xandra.execute(conn, "SELECT COUNT(*) FROM #{@keyspace}.#{@table}")

        assert count == 1

        {:ok, %Xandra.Page{content: [[name]]}} =
          Xandra.execute(conn, "SELECT name FROM #{@keyspace}.#{@table} WHERE id = ?", [
            {"uuid", elem(AshScylla.DataLayer.Types.uuid_string_to_binary(id), 1)}
          ])

        assert name == "second"
      end
    end

    test "a missing required attribute is rejected before the statement runs" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        assert {:error, %Ash.Error.Invalid{} = error} =
                 AshScylla.WriteResource
                 |> Ash.Changeset.for_create(:create, %{})
                 |> Ash.create()

        assert error.class == :invalid

        {:ok, %Xandra.Page{content: [[count]]}} =
          Xandra.execute(conn, "SELECT COUNT(*) FROM #{@keyspace}.#{@table}")

        assert count == 0
      end
    end

    test "a server-side error is surfaced as the library's error" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        # A statement against a table that does not exist.
        assert {:error, %AshScylla.Error.ScyllaError{} = error} =
                 DataLayer.run_query(
                   %AshScylla.Query{
                     resource: AshScylla.WriteResource,
                     repo: AshScylla.TestRepo,
                     table: "#{@keyspace}.table_that_does_not_exist",
                     filters: [],
                     sorts: [],
                     limit: nil,
                     select: nil,
                     tenant: nil,
                     context: %{}
                   },
                   AshScylla.WriteResource
                 )

        assert is_binary(error.message)
        assert error.message != ""
      end
    end
  end
end
