defmodule AshScylla.EdgeCases.AggregatesTest do
  @moduledoc """
  The aggregates of a read, against a real ScyllaDB.

  A count, a sum, an average, a minimum and a maximum are asserted to
  compute the value they are documented to compute — and an aggregate over no
  rows at all is asserted to answer with the aggregate's default.
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias AshScylla.AggregateResource

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_aggregate_test"
  @table "aggregate_items"
  @bucket "b1"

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
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (bucket TEXT, seq BIGINT, amount DOUBLE, PRIMARY KEY ((bucket), seq))"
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

  # Five rows: three in the first bucket (worth 10.0, 20.0 and 5.0) and two
  # in the second one (worth 1.0 and 2.0).
  defp seed do
    rows =
      [{@bucket, 1, 10.0}, {@bucket, 2, 20.0}, {@bucket, 3, 5.0}, {"b2", 1, 1.0}, {"b2", 2, 2.0}]

    for {bucket, seq, amount} <- rows do
      {:ok, _record} =
        AggregateResource
        |> Ash.Changeset.for_create(:create, %{bucket: bucket, seq: seq, amount: amount})
        |> Ash.create()
    end

    :ok
  end

  defp all_rows_query do
    AggregateResource |> Ash.Query.for_read(:read, %{})
  end

  defp empty_query do
    AggregateResource
    |> Ash.Query.for_read(:read, %{})
    |> Ash.Query.filter(bucket: "no-such-bucket")
  end

  describe "an aggregate over the rows of the table" do
    setup do
      seed()
      :ok
    end

    test "a count answers with the number of rows" do
      assert Ash.count!(all_rows_query()) == 5
    end

    test "a sum answers with the sum of the field" do
      assert Ash.sum!(all_rows_query(), :amount) == 38.0
    end

    test "an average answers with the average of the field" do
      assert Ash.avg!(all_rows_query(), :amount) == 38.0 / 5
    end

    test "a minimum answers with the smallest value of the field" do
      assert Ash.min!(all_rows_query(), :amount) == 1.0
    end

    test "a maximum answers with the largest value of the field" do
      assert Ash.max!(all_rows_query(), :amount) == 20.0
    end
  end

  describe "an aggregate over no rows" do
    test "a count answers with zero" do
      assert Ash.count!(empty_query()) == 0
    end

    test "a sum answers with the aggregate's default" do
      assert Ash.sum!(empty_query(), :amount) == 0
    end
  end

  describe "a grouped aggregate" do
    setup do
      seed()
      :ok
    end

    test "answers with one result per group" do
      results = grouped_count()

      assert length(results) == 2

      counts =
        results
        |> Map.new(fn row -> {row.bucket, row.total} end)
        |> Map.to_list()
        |> Enum.sort()

      assert counts == [{"b1", 3}, {"b2", 2}]
    end
  end

  # A grouped aggregate read. The grouping is requested through the query's
  # context, which is where the data layer picks it up.
  defp grouped_count do
    query =
      AggregateResource
      |> Ash.Query.for_read(:read, %{})

    aggregate = %Ash.Query.Aggregate{
      name: :total,
      kind: :count,
      field: nil,
      relationship_path: [],
      resource: AggregateResource,
      default_value: 0,
      query: nil
    }

    query = Ash.Query.set_context(query, %{group_by: [:bucket]})

    {:ok, data_layer_query} = Ash.Query.data_layer_query(query)

    {:ok, %{total: rows}} =
      AshScylla.DataLayer.run_aggregate_query(data_layer_query, [aggregate], AggregateResource)

    rows
  end
end
