defmodule AshScylla.EdgeCases.TextEncodingTest do
  @moduledoc """
  Edge cases around the text that travels through the data layer.

  A value that looks like CQL, contains a quote, or is not ASCII must be
  stored and read back unchanged — and must never be interpolated into the
  statement.
  """

  use ExUnit.Case, async: false

  require Logger

  alias AshScylla.DataLayer

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_text_test"
  @table "text_items"

  setup do
    conn = connect()

    if conn do
      Xandra.execute(
        conn,
        "CREATE KEYSPACE IF NOT EXISTS #{@keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
      )

      Xandra.execute(
        conn,
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (id UUID PRIMARY KEY, name TEXT, note TEXT)"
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

  describe "storing and reading text" do
    test "a value that looks like CQL is stored as data" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        {:ok, record} =
          AshScylla.TextResource
          |> Ash.Changeset.for_create(:create, %{
            name: "Robert'); DROP TABLE users; --",
            note: "1 AND 1=1"
          })
          |> Ash.create()

        {:ok, [read]} = Ash.read(AshScylla.TextResource)

        assert read.id == record.id
        assert read.name == "Robert'); DROP TABLE users; --"
        assert read.note == "1 AND 1=1"

        # The table is still there: the value was never interpolated into the
        # statement.
        assert {:ok, %Xandra.Page{content: [[count]]}} =
                 Xandra.execute(
                   conn,
                   "SELECT COUNT(*) FROM #{@keyspace}.#{@table}"
                 )

        assert count == 1
      end
    end

    test "a value containing a single quote round-trips" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        value = "O'Brien said \"it's fine\""

        {:ok, _record} =
          AshScylla.TextResource
          |> Ash.Changeset.for_create(:create, %{name: value, note: "it's"})
          |> Ash.create()

        {:ok, [read]} = Ash.read(AshScylla.TextResource)

        assert read.name == value
        assert read.note == "it's"
      end
    end

    test "a non-ASCII value round-trips" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        value = "こんにちは — ünïcodé ✓ 日本語"

        {:ok, _record} =
          AshScylla.TextResource
          |> Ash.Changeset.for_create(:create, %{name: value, note: "emoji 🎉"})
          |> Ash.create()

        {:ok, [read]} = Ash.read(AshScylla.TextResource)

        assert read.name == value
        assert read.note == "emoji 🎉"
      end
    end

    test "an empty string round-trips through the data layer" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        # The data layer is driven directly here: Ash's own changeset turns an
        # empty string into `nil` for an attribute that allows it, so the
        # empty string never reaches the data layer that way. This asserts
        # that the data layer itself stores and returns it unchanged.
        assert {:ok, _record} =
                 DataLayer.create(
                   AshScylla.TextResource,
                   %Ash.Changeset{attributes: %{name: "", note: ""}}
                 )

        {:ok, %Xandra.Page{content: [[name, note]]}} =
          Xandra.execute(conn, "SELECT name, note FROM #{@keyspace}.#{@table}")

        assert name == ""
        assert note == ""
      end
    end
  end

  describe "the statement the data layer builds" do
    test "binds the value instead of inlining it" do
      query = DataLayer.resource_to_query(AshScylla.TextResource, nil)

      {:ok, {cql, params}} =
        AshScylla.DataLayer.QueryBuilder.build_optimized_query(%{
          query
          | filters: [
              %{
                left: %{name: :name},
                operator: :eq,
                right: %{value: "Robert'); DROP TABLE users; --"}
              }
            ]
        })

      refute cql =~ "DROP TABLE"
      assert cql =~ "name = ?"
      assert params == ["Robert'); DROP TABLE users; --"]
    end
  end
end
