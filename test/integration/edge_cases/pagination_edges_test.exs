defmodule AshScylla.EdgeCases.PaginationEdgesTest do
  @moduledoc """
  Edge cases around keyset pagination.

  A keyset cursor identifies a row, and the page that follows it has to
  contain exactly the rows on the other side of it — no row repeated, no row
  skipped, and an empty page once the cursor is on the last row.

  The resource under test is keyed by `PRIMARY KEY ((bucket), seq)`: `bucket`
  is the partition key and `seq` the clustering column. ScyllaDB can only
  order the rows of a single partition, so every read in this file restricts
  the partition key — which is what a keyset-paginated read of such a table
  has to do.
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias AshScylla.PagedResource

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_paged_test"
  @table "paged_items"
  @bucket "b1"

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
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (bucket TEXT, seq BIGINT, name TEXT, PRIMARY KEY ((bucket), seq))"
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

  # Writes `count` rows into the table, with `seq` running from 1.
  defp seed(count) do
    for seq <- 1..count do
      {:ok, _record} =
        PagedResource
        |> Ash.Changeset.for_create(:create, %{bucket: @bucket, seq: seq, name: "row-#{seq}"})
        |> Ash.create()

      seq
    end

    :ok
  end

  defp read_page(opts) do
    PagedResource
    |> Ash.Query.for_read(:read, %{})
    |> Ash.Query.filter(bucket: @bucket)
    |> Ash.Query.page(opts)
    |> Ash.read!()
  end

  defp seqs(%Ash.Page.Keyset{results: results}), do: Enum.map(results, & &1.seq)

  # The cursor of a record — the value a client hands back to read the page
  # on the other side of it.
  defp cursor_of(record), do: record.__metadata__[:keyset]

  defp cursor_for(seq) do
    Base.encode64(:erlang.term_to_binary([@bucket, seq]))
  end

  describe "a page that follows a cursor" do
    test "contains exactly the rows after the cursor's row" do
      seed(5)

      first = read_page(limit: 2)
      assert seqs(first) == [1, 2]

      second = read_page(limit: 2, after: cursor_of(List.last(first.results)))
      assert seqs(second) == [3, 4]
    end

    test "does not repeat or skip a row across two pages" do
      seed(6)

      first = read_page(limit: 3)
      second = read_page(limit: 3, after: cursor_of(List.last(first.results)))

      assert seqs(first) ++ seqs(second) == [1, 2, 3, 4, 5, 6]
    end
  end

  describe "a page that precedes a cursor" do
    test "contains exactly the rows before the cursor's row" do
      seed(5)

      page = read_page(limit: 3)
      cursor = cursor_of(List.last(page.results))

      # The cursor is on row 3, so the rows before it are 1 and 2.
      before = read_page(limit: 2, before: cursor)
      assert seqs(before) == [1, 2]
    end

    test "contains the rows closest to the cursor when there are more than fit" do
      seed(6)

      page = read_page(limit: 3)
      cursor = cursor_of(List.last(page.results))

      # The cursor is on row 3; the two rows before it are 2 and 1.
      before = read_page(limit: 2, before: cursor)
      assert seqs(before) == [1, 2]
    end
  end

  describe "a cursor on the last row" do
    test "returns an empty page rather than repeating the first one" do
      seed(3)

      after_page = read_page(limit: 3, after: cursor_for(3))
      assert seqs(after_page) == []
    end
  end

  describe "a page beyond the last" do
    test "returns an empty page" do
      seed(2)

      after_page = read_page(limit: 10, after: cursor_for(2))
      assert seqs(after_page) == []
    end
  end

  describe "an empty table" do
    test "returns an empty page" do
      page = read_page(limit: 10)
      assert seqs(page) == []
    end
  end

  describe "the page-size boundary" do
    test "a page that holds exactly the remaining rows is the last one" do
      seed(3)

      page = read_page(limit: 3)
      assert seqs(page) == [1, 2, 3]
      refute page.more?
    end

    test "a page one row short of the end still has a row after it" do
      seed(3)

      page = read_page(limit: 2)
      assert seqs(page) == [1, 2]
      assert page.more?

      after_page = read_page(limit: 3, after: cursor_of(List.last(page.results)))
      assert seqs(after_page) == [3]
    end
  end

  describe "a malformed cursor" do
    test "fails with Ash's InvalidKeyset error" do
      seed(2)

      assert {:error, error} =
               PagedResource
               |> Ash.Query.for_read(:read, %{})
               |> Ash.Query.filter(bucket: @bucket)
               |> Ash.Query.page(limit: 2, after: "not-a-cursor")
               |> Ash.read()

      assert %Ash.Error.Invalid{errors: [%Ash.Error.Page.InvalidKeyset{} = invalid]} = error
      assert invalid.value == "not-a-cursor"
    end
  end

  describe "a read whose partition key is not restricted" do
    test "is refused with an explicit error" do
      seed(2)

      assert {:error, error} =
               PagedResource
               |> Ash.Query.for_read(:read, %{})
               |> Ash.Query.page(limit: 2)
               |> Ash.read()

      assert Exception.message(error) =~ "cannot be ordered"
    end
  end
end
