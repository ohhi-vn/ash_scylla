defmodule AshScylla.EdgeCases.EmptyAndNullTest do
  @moduledoc """
  Edge cases around empty and null data.

  A read that matches nothing, an attribute that was left unset, and a
  collection that was written empty are all asserted against the database
  rather than against a stub.
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias AshScylla.CollectionResource

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_collection_test"
  @table "collection_items"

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
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (id UUID, note TEXT, tags LIST<TEXT>, PRIMARY KEY (id))"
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

  defp create(attrs) do
    CollectionResource
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create()
  end

  defp read(id) do
    CollectionResource
    |> Ash.Query.for_read(:read, %{})
    |> Ash.Query.filter(id: id)
    |> Ash.read!()
    |> List.first()
  end

  describe "a read that matches nothing" do
    test "returns an empty list" do
      assert [] = CollectionResource |> Ash.Query.for_read(:read, %{}) |> Ash.read!()
    end

    test "returns an empty list for a filter that matches nothing" do
      {:ok, _record} = create(%{id: Ash.UUID.generate(), note: "present"})

      assert [] =
               CollectionResource
               |> Ash.Query.for_read(:read, %{})
               |> Ash.Query.filter(id: Ash.UUID.generate())
               |> Ash.read!()
    end
  end

  describe "an optional attribute left unset" do
    test "is stored as null" do
      id = Ash.UUID.generate()

      assert {:ok, record} = create(%{id: id})
      assert record.note == nil

      stored = read(id)
      assert stored.id == id
      assert stored.note == nil
    end
  end

  describe "an empty collection" do
    test "is stored, and read back as ScyllaDB represents it" do
      id = Ash.UUID.generate()

      assert {:ok, _record} = create(%{id: id, tags: []})

      # ScyllaDB has no representation for "an empty list" that differs from
      # "no value at all": an empty collection is stored as null and read
      # back as null.
      stored = read(id)
      assert stored.id == id
      assert stored.tags == nil
    end
  end

  describe "a null element inside a collection" do
    test "is refused by the server and surfaced as the library's error" do
      id = Ash.UUID.generate()

      # ScyllaDB does not allow a null element inside a collection: the write
      # is refused by the server rather than silently dropping the element.
      assert {:error, error} = create(%{id: id, tags: ["a", nil]})
      assert Exception.message(error) != ""
    end
  end

  describe "a collection with values" do
    test "round-trips exactly" do
      id = Ash.UUID.generate()

      assert {:ok, _record} = create(%{id: id, tags: ["a", "b"]})

      stored = read(id)
      assert stored.tags == ["a", "b"]
    end
  end
end
