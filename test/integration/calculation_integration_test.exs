defmodule AshScylla.CalcResource do
  @moduledoc false

  use Ash.Resource,
    domain: AshScylla.CalcDomain,
    data_layer: AshScylla.DataLayer

  # Only the `scylla` macro is imported: the DSL also exports getter
  # functions whose names clash with Ash's own DSL (`calculations/1`).
  import AshScylla.DataLayer.Dsl, only: [scylla: 1]
  import Ash.Expr

  scylla do
    repo(AshScylla.TestRepo)
    table("calc_items")
    keyspace("ash_scylla_calc_test")
    consistency(:one)
    # The tests filter on `name` and `score`, so they have to be
    # queryable columns.
    secondary_index(:name)
    secondary_index(:score)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
    attribute(:score, :integer, public?: true)
  end

  calculations do
    # An expression calculation: the expression is evaluated in Elixir,
    # because CQL cannot express it.
    calculate(:name_length, :integer, expr(string_length(name)))
  end

  actions do
    defaults([:create, :read, :update, :destroy])
  end
end

defmodule AshScylla.CalcDomain do
  @moduledoc false

  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshScylla.CalcResource)
  end
end

defmodule AshScylla.CalculationIntegrationTest do
  @moduledoc """
  Integration tests for calculations on a resource read through the data layer.

  CQL cannot evaluate an arbitrary Ash expression, so a calculation is either
  evaluated in Elixir by Ash after the read, or by the data layer when Ash
  asks it to. Both paths are exercised here, against a real ScyllaDB.
  """

  use ExUnit.Case, async: false

  # The expression DSL (`name == "..."`) is used to build the filters below.
  import Ash.Expr

  require Ash.Query
  require Logger

  alias AshScylla.DataLayer

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached. The
  # reason is evaluated when this module is loaded, which is after
  # `test/test_helper.exs` has run, so the reachability probe is already
  # memoised.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @keyspace "ash_scylla_calc_test"
  @table "calc_items"

  setup do
    conn = connect()

    if conn do
      Xandra.execute(
        conn,
        "CREATE KEYSPACE IF NOT EXISTS #{@keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
      )

      Xandra.execute(
        conn,
        "CREATE TABLE IF NOT EXISTS #{@keyspace}.#{@table} (id UUID PRIMARY KEY, name TEXT, score BIGINT)"
      )

      Xandra.execute(conn, "TRUNCATE #{@keyspace}.#{@table}")
    end

    # The data layer issues its statements through the repository, which
    # needs a running connection.
    started_repo = start_test_repo()

    on_exit(fn ->
      # Both connections are linked to the test process, so they may already
      # be gone by the time the suite tears down.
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

  defp start_test_repo do
    nodes = Application.get_env(:ash_scylla, AshScylla.TestRepo)[:nodes] || ["127.0.0.1:9042"]

    case AshScylla.Connection.start_link(
           name: AshScylla.TestRepo,
           nodes: nodes,
           keyspace: @keyspace,
           connect_timeout: 15_000
         ) do
      {:ok, _pid} ->
        true

      {:error, {:already_started, _pid}} ->
        false

      {:error, _reason} ->
        false
    end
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

  defp insert(conn, id, name, score) do
    {:ok, uuid_bin} = AshScylla.DataLayer.Types.uuid_string_to_binary(id)

    Xandra.execute!(
      conn,
      "INSERT INTO #{@keyspace}.#{@table} (id, name, score) VALUES (?, ?, ?)",
      [{"uuid", uuid_bin}, {"text", name}, {"bigint", score}]
    )
  end

  describe "a read with an expression calculation" do
    test "completes and returns the calculated value on every record" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        insert(conn, "11111111-1111-1111-1111-111111111111", "hello", 1)
        insert(conn, "22222222-2222-2222-2222-222222222222", "worldly", 2)

        {:ok, records} =
          AshScylla.CalcResource
          |> Ash.Query.load(:name_length)
          |> Ash.read()

        assert length(records) == 2

        for record <- records do
          assert record.name_length == String.length(record.name)
        end
      end
    end

    test "over a result set that matches nothing" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        insert(conn, "33333333-3333-3333-3333-333333333333", "only", 1)

        {:ok, records} =
          AshScylla.CalcResource
          |> Ash.Query.filter(expr(name == "nothing-matches-this"))
          |> Ash.Query.load(:name_length)
          |> Ash.read()

        assert records == []
      end
    end

    test "over a result set that matches only some rows" do
      conn = connect()

      if is_nil(conn) do
        Logger.warning("No ScyllaDB connection available — skipping test")
      else
        insert(conn, "44444444-4444-4444-4444-444444444444", "alpha", 1)
        insert(conn, "55555555-5555-5555-5555-555555555555", "beta", 2)
        insert(conn, "66666666-6666-6666-6666-666666666666", "gamma", 3)

        {:ok, records} =
          AshScylla.CalcResource
          |> Ash.Query.filter(expr(score > 1))
          |> Ash.Query.load(:name_length)
          |> Ash.read()

        assert length(records) == 2

        for record <- records do
          assert record.name_length == String.length(record.name)
        end
      end
    end
  end

  describe "the data layer's calculation callbacks" do
    test "add_calculations/3 stores the calculation and calculate/3 evaluates it" do
      query = DataLayer.resource_to_query(AshScylla.CalcResource, nil)

      calculation = %Ash.Query.Calculation{
        name: :name_length,
        module: nil,
        opts: []
      }

      assert {:ok, query} =
               DataLayer.add_calculations(query, [{calculation, 1}], AshScylla.CalcResource)

      assert [{^calculation, _expression}] = query.context.calculations

      assert {:ok, [1]} = DataLayer.calculate(AshScylla.CalcResource, [1], %{})
    end

    test "add_calculations/3 rejects a calculation that references an unknown attribute" do
      query = DataLayer.resource_to_query(AshScylla.CalcResource, nil)

      calculation = %Ash.Query.Calculation{name: :bad, module: nil, opts: []}

      assert_raise AshScylla.Error, ~r/references unknown column/, fn ->
        DataLayer.add_calculations(
          query,
          [{calculation, %Ash.Query.Ref{attribute: :not_an_attribute}}],
          AshScylla.CalcResource
        )
      end
    end
  end
end
