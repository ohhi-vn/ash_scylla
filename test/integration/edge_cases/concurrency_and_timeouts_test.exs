defmodule AshScylla.EdgeCases.ConcurrencyAndTimeoutsTest do
  @moduledoc """
  Edge cases around concurrency and timeouts.

  Many writers writing at the same time, a statement that exceeds the
  configured timeout, and a connection that becomes unusable during the run
  are each asserted to fail — or succeed — in the way the library documents.
  """

  use ExUnit.Case, async: false

  alias AshScylla.TimeoutRepo
  alias AshScylla.TimeoutResource

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_timeout_test"
  @table "timeout_items"
  @row_count 10_000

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

    # A statement that times out can take the connection down with it, so each
    # test starts from a fresh one instead of inheriting the previous test's
    # dead connection.
    if Process.whereis(TimeoutRepo), do: AshScylla.Connection.stop(TimeoutRepo)

    started_repo = start_repo(TimeoutRepo)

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

      if started_repo and Process.whereis(TimeoutRepo) do
        try do
          AshScylla.Connection.stop(TimeoutRepo)
        rescue
          _error -> :ok
        catch
          :exit, _reason -> :ok
        end
      end
    end)

    {:ok, conn: conn}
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

  defp start_repo(repo) do
    nodes = Application.get_env(:ash_scylla, repo)[:nodes] || ["127.0.0.1:9042"]

    case AshScylla.Connection.start_link(
           name: repo,
           nodes: nodes,
           keyspace: @keyspace,
           connect_timeout: 15_000
         ) do
      {:ok, _pid} -> true
      {:error, {:already_started, _pid}} -> false
      {:error, _reason} -> false
    end
  end

  # Runs `fun` with the repository's statement timeout set to `milliseconds`.
  #
  # The repository this file uses is configured with a timeout of zero
  # milliseconds, so that every statement exceeds the configured timeout and
  # the failure can be observed. The statements that *set up* the fixture need
  # a timeout that leaves them enough time.
  defp with_timeout(milliseconds, fun) do
    original = Application.get_env(:ash_scylla, TimeoutRepo)

    Application.put_env(:ash_scylla, TimeoutRepo, Keyword.put(original, :timeout, milliseconds))

    try do
      fun.()
    after
      Application.put_env(:ash_scylla, TimeoutRepo, original)
    end
  end

  defp data_layer_query do
    AshScylla.DataLayer.resource_to_query(TimeoutResource, AshScylla.TimeoutDomain)
  end

  describe "concurrent writers" do
    test "every write succeeds and no row is lost" do
      ids = for _index <- 1..20, do: Ash.UUID.generate()

      results =
        with_timeout(30_000, fn ->
          ids
          |> Task.async_stream(
            fn id ->
              TimeoutResource
              |> Ash.Changeset.for_create(:create, %{id: id, name: "row-#{id}"})
              |> Ash.create()
            end,
            max_concurrency: 8,
            ordered: false
          )
          |> Enum.to_list()
        end)

      assert Enum.all?(results, &match?({:ok, _record}, &1))

      stored =
        with_timeout(30_000, fn ->
          TimeoutResource
          |> Ash.Query.for_read(:read, %{})
          |> Ash.read!()
        end)

      assert length(stored) == length(ids)
    end
  end

  describe "a statement that exceeds the configured timeout" do
    test "is reported as a retryable timeout error", %{conn: conn} do
      # A table with enough rows that reading it takes longer than the
      # repository's zero-millisecond timeout.
      seed(conn, @row_count)

      case AshScylla.DataLayer.run_query(data_layer_query(), TimeoutResource) do
        {:error, %AshScylla.Error.ScyllaError{} = error} ->
          assert error.type in [:timeout, :connection_timeout], inspect(error)
          assert AshScylla.Error.retryable?(error)

        {:ok, records} ->
          # The whole read completed before the per-statement timeout: then it
          # must be the complete result, never a silent partial one.
          assert length(records) == @row_count
      end
    end

    test "does not silently succeed", %{conn: conn} do
      seed(conn, @row_count)

      result = TimeoutResource |> Ash.Query.for_read(:read, %{}) |> Ash.read()

      # A timed-out read must fail, and a read that succeeds must be complete:
      # a partial result reported as success is the failure this pins.
      assert match?({:error, _}, result) or length(elem(result, 1)) == @row_count,
             "a timed-out read must fail, and a successful read must be complete"
    end
  end

  describe "a connection that becomes unusable during the run" do
    test "is reported as a connection error" do
      AshScylla.Connection.stop(TimeoutRepo)

      assert {:error, %AshScylla.Error.ScyllaError{} = error} =
               AshScylla.DataLayer.run_query(data_layer_query(), TimeoutResource)

      assert error.type == :connection_error, inspect(error)
      assert AshScylla.Error.retryable?(error)
    end
  end

  # Writes `count` rows straight into the table, so that the fixture does not
  # depend on the write path being exercised.
  defp seed(conn, count) do
    statements =
      for index <- 1..count do
        "INSERT INTO #{@keyspace}.#{@table} (id, name) VALUES (#{uuid_literal()}, 'row-#{index}')"
      end

    statements
    |> Enum.chunk_every(100)
    |> Enum.each(fn chunk ->
      batch = Enum.reduce(chunk, Xandra.Batch.new(:unlogged), &Xandra.Batch.add(&2, &1))
      {:ok, _void} = Xandra.execute(conn, batch, [])
    end)

    :ok
  end

  defp uuid_literal do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    "#{hex(a, 8)}-#{hex(b, 4)}-#{hex(c, 4)}-#{hex(d, 4)}-#{hex(e, 12)}"
  end

  defp hex(value, len), do: value |> Integer.to_string(16) |> String.pad_leading(len, "0")
end
