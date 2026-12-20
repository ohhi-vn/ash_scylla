defmodule AshScylla.EdgeCases.ReadCompletenessTest do
  @moduledoc """
  A read has to return every row the statement matches.

  CQL's `LIMIT` applies to the statement, not to the page the driver happens
  to receive, so a result that spans several server pages used to be truncated
  at the first one. The read path drains the pages instead.

  The connection used here is started with a page size of five rows, so a read
  of twelve rows has to follow three server pages.
  """

  use ExUnit.Case, async: false

  alias AshScylla.PagedReadRepo
  alias AshScylla.PagedReadResource

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_paged_read_test"
  @table "paged_read_items"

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
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (id UUID, seq BIGINT, PRIMARY KEY (id))"
      )

      Xandra.execute(conn, "TRUNCATE #{@keyspace}.#{@table}")
    end

    started_repo = start_repo()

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

      if started_repo and Process.whereis(PagedReadRepo) do
        try do
          AshScylla.Connection.stop(PagedReadRepo)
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

  defp start_repo do
    nodes = Application.get_env(:ash_scylla, PagedReadRepo)[:nodes] || ["127.0.0.1:9042"]

    case AshScylla.Connection.start_link(
           name: PagedReadRepo,
           nodes: nodes,
           keyspace: @keyspace,
           connect_timeout: 15_000
         ) do
      {:ok, _pid} -> true
      {:error, {:already_started, _pid}} -> false
      {:error, _reason} -> false
    end
  end

  defp seed(count) do
    for seq <- 1..count do
      {:ok, _record} =
        PagedReadResource
        |> Ash.Changeset.for_create(:create, %{id: Ash.UUID.generate(), seq: seq})
        |> Ash.create()

      seq
    end

    :ok
  end

  defp read_all do
    PagedReadResource
    |> Ash.Query.for_read(:read, %{})
    |> Ash.read!()
  end

  describe "a read whose result spans several server pages" do
    test "returns every matching row" do
      seed(12)

      records = read_all()

      assert length(records) == 12
      assert Enum.map(records, & &1.seq) |> Enum.sort() == Enum.to_list(1..12)
    end

    test "applies the query's limit to the rows it accumulated" do
      seed(12)

      records =
        PagedReadResource
        |> Ash.Query.for_read(:read, %{})
        |> Ash.Query.limit(7)
        |> Ash.read!()

      assert length(records) == 7
    end

    test "returns a result that fits in one page in full" do
      seed(3)

      assert length(read_all()) == 3
    end
  end

  describe "a heavy read" do
    test "120 rows spanning two dozen server pages come back exactly once each" do
      seed(120)

      records = read_all()

      assert length(records) == 120
      assert records |> Enum.map(& &1.seq) |> Enum.sort() == Enum.to_list(1..120)
      assert records |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 120
    end
  end
end
