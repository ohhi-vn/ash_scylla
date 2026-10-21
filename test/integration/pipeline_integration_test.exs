defmodule AshScylla.DataLayer.PipelineTest do
  @moduledoc """
  Full pipeline integration tests: DSL → DataLayer → QueryBuilder → Xandra → ScyllaDB.
  Tests the complete flow from resource configuration through to actual database
  operations, verifying that the DataLayer correctly bridges Ash resources and
  ScyllaDB via Xandra.
  Uses testcontainer_ex 0.6 ScyllaContainer for container lifecycle management (Podman).
  """

  use ExUnit.Case, async: false

  require Logger

  # Enable source annotations for debugging (see https://spark.hexdocs.pm/use-source-annotations.html)
  setup do
    debug_info? = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, true)
    on_exit(fn -> Code.put_compiler_option(:debug_info, debug_info?) end)
    :ok
  end

  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.QueryBuilder
  alias AshScylla.ScyllaContainer, warn: false
  alias AshScylla.TestRepo
  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached. The
  # reason is evaluated when this module is loaded, which is after
  # `test/test_helper.exs` has run, so the reachability probe is already
  # memoised.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()
  # ── Container config ────────────────────────────────────────────────────────

  defp scylla_container_config do
    ScyllaContainer.new()
    |> ScyllaContainer.with_image("scylladb/scylla:5.4")
    |> ScyllaContainer.with_cmd([
      "--smp",
      "1",
      "--memory",
      "512M",
      "--developer-mode",
      "1"
    ])
    |> ScyllaContainer.with_wait_timeout(120_000)
  end

  # When SCYLLA_DIRECT is set, connect directly to a ScyllaDB instance
  # at the given host/port instead of spinning up a test container.
  defp direct_connect?, do: System.get_env("SCYLLA_DIRECT") != nil

  defp direct_host do
    System.get_env("SCYLLA_HOST") ||
      case System.get_env("SCYLLA_NODES") do
        nil -> "127.0.0.1"
        nodes -> nodes |> String.split(",") |> hd() |> String.split(":") |> hd()
      end
  end

  defp direct_port do
    case System.get_env("SCYLLA_PORT") do
      nil ->
        case System.get_env("SCYLLA_NODES") do
          nil ->
            9042

          nodes ->
            nodes
            |> String.split(",")
            |> hd()
            |> String.split(":")
            |> List.last()
            |> String.to_integer()
        end

      port ->
        String.to_integer(port)
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp uid, do: generate_uuid()

  defp generate_uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    hex =
      "#{format_hex(a, 8)}#{format_hex(b, 4)}#{format_hex(c, 4)}#{format_hex(d, 4)}#{format_hex(e, 12)}"

    String.downcase(hex)
    |> String.to_charlist()
    |> then(fn chars ->
      {a, rest} = Enum.split(chars, 8)
      {b, rest} = Enum.split(rest, 4)
      {c, rest} = Enum.split(rest, 4)
      {d, e} = Enum.split(rest, 4)
      Enum.join([a, b, c, d, e], "-")
    end)
  end

  defp format_hex(value, len) do
    value |> Integer.to_string(16) |> String.pad_leading(len, "0")
  end

  defp connect_with_retry(host, port, retries) when is_integer(retries) do
    case Xandra.start_link(nodes: ["#{host}:#{port}"], connect_timeout: 10_000) do
      {:ok, conn} ->
        case wait_for_cql(conn, 10) do
          :ok ->
            conn

          {:error, _} when retries > 0 ->
            Xandra.stop(conn)
            Process.sleep(3_000)
            connect_with_retry(host, port, retries - 1)

          {:error, reason} ->
            Xandra.stop(conn)
            raise "ScyllaDB not ready: #{inspect(reason)}"
        end

      {:error, _} when retries > 0 ->
        Process.sleep(3_000)
        connect_with_retry(host, port, retries - 1)

      {:error, reason} ->
        raise "Failed to connect to ScyllaDB: #{inspect(reason)}"
    end
  end

  defp wait_for_cql(conn, retries) when is_integer(retries) do
    case Xandra.execute(conn, "SELECT now() FROM system.local") do
      {:ok, _} ->
        :ok

      {:error, _} when retries > 0 ->
        Process.sleep(1_000)
        wait_for_cql(conn, retries - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Drops the tables this file owns. The keyspace itself is shared with the
  # test-support resources, so it is left in place.
  defp drop_pipeline_tables(conn) do
    for table <- ["users", "test_users"] do
      Xandra.execute(conn, "DROP TABLE IF EXISTS ash_scylla_test.#{table}")
    end
  end

  defp ensure_pipeline_schema(conn) do
    case wait_for_cql(conn, 15) do
      :ok ->
        {:ok, _} =
          Xandra.execute(
            conn,
            "CREATE KEYSPACE IF NOT EXISTS ash_scylla_test WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
          )

        {:ok, _} =
          Xandra.execute(
            conn,
            "CREATE TABLE IF NOT EXISTS ash_scylla_test.users (id UUID PRIMARY KEY, name TEXT, email TEXT, age INT, status TEXT, created_at TIMESTAMP)"
          )

        # `AshScylla.TestResourceWithIndexes` maps to the `test_users` table.
        {:ok, _} =
          Xandra.execute(
            conn,
            "CREATE TABLE IF NOT EXISTS ash_scylla_test.test_users (id UUID PRIMARY KEY, name TEXT, email TEXT, age INT, status TEXT, created_at TIMESTAMP)"
          )

        {:ok, _} =
          Xandra.execute(
            conn,
            "CREATE INDEX IF NOT EXISTS idx_test_users_email ON ash_scylla_test.test_users (email)"
          )

      {:error, reason} ->
        raise "ScyllaDB not ready for ensure_pipeline_schema: #{inspect(reason)}"
    end
  end

  # ── Setup: ensure schema exists ─────────────────────────────────────────────

  setup_all do
    if System.get_env("TEST_CLUSTER") == "true" do
      Logger.warning("TEST_CLUSTER=true set — skipping PipelineTest (container-only)")
      %{conn: nil, scylla: nil}
    else
      if direct_connect?() do
        host = direct_host()
        port = direct_port()
        conn = connect_with_retry(host, port, 30)

        # Drop the *tables* first so a stale schema from a previous run
        # (e.g. a `users` table without the `email` column) doesn't linger.
        # CREATE KEYSPACE/TABLE IF NOT EXISTS are no-ops when the objects
        # already exist, which would otherwise leave us with an incompatible
        # schema and cause `CREATE INDEX` to fail with
        # "No column definition found for column email".
        #
        # Only the tables are dropped, never the keyspace: `ash_scylla_test`
        # is shared with the test-support resources and with other test
        # files, and dropping it would take their tables away mid-run.
        drop_pipeline_tables(conn)

        Xandra.execute!(
          conn,
          "CREATE KEYSPACE IF NOT EXISTS ash_scylla_test WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
        )

        Xandra.execute!(
          conn,
          "CREATE TABLE IF NOT EXISTS ash_scylla_test.users (id UUID PRIMARY KEY, name TEXT, email TEXT, age INT, status TEXT, created_at TIMESTAMP)"
        )

        Xandra.execute!(
          conn,
          "CREATE INDEX IF NOT EXISTS idx_users_email ON ash_scylla_test.users (email)"
        )

        Xandra.execute!(
          conn,
          "CREATE INDEX IF NOT EXISTS idx_users_status ON ash_scylla_test.users (status)"
        )

        Xandra.execute!(
          conn,
          "CREATE INDEX IF NOT EXISTS idx_users_age ON ash_scylla_test.users (age)"
        )

        %{conn: conn, scylla: :direct}
      else
        case AshScylla.Test.ContainerEngine.ensure_running() do
          :ok ->
            case ScyllaContainer.start(scylla_container_config()) do
              {:ok, container} ->
                host = ScyllaContainer.host(container)
                port = ScyllaContainer.port(container)
                conn = connect_with_retry(host, port, 60)

                drop_pipeline_tables(conn)

                Xandra.execute!(
                  conn,
                  "CREATE KEYSPACE IF NOT EXISTS ash_scylla_test WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
                )

                Xandra.execute!(
                  conn,
                  "CREATE TABLE IF NOT EXISTS ash_scylla_test.users (id UUID PRIMARY KEY, name TEXT, email TEXT, age INT, status TEXT, created_at TIMESTAMP)"
                )

                Xandra.execute!(
                  conn,
                  "CREATE INDEX IF NOT EXISTS idx_users_email ON ash_scylla_test.users (email)"
                )

                Xandra.execute!(
                  conn,
                  "CREATE INDEX IF NOT EXISTS idx_users_status ON ash_scylla_test.users (status)"
                )

                Xandra.execute!(
                  conn,
                  "CREATE INDEX IF NOT EXISTS idx_users_age ON ash_scylla_test.users (age)"
                )

                Xandra.stop(conn)

                on_exit(fn -> ScyllaContainer.stop(container.container_id) end)

                %{conn: nil, scylla: :container, container_host: host, container_port: port}

              {:error, reason} ->
                Logger.warning(
                  "Failed to start ScyllaDB container: #{inspect(reason)}. Skipping integration tests."
                )

                %{conn: nil, scylla: nil}
            end

          {:error, reason} ->
            Logger.warning(
              "Container engine not available: #{inspect(reason)}. Skipping integration tests."
            )

            %{conn: nil, scylla: nil}
        end
      end
    end
  end

  setup context do
    case Map.fetch(context, :scylla) do
      {:ok, :direct} ->
        conn = connect_with_retry(direct_host(), direct_port(), 5)
        ensure_pipeline_schema(conn)
        %{conn: conn}

      {:ok, :container} ->
        conn = connect_with_retry(context.container_host, context.container_port, 5)
        ensure_pipeline_schema(conn)
        %{conn: conn}

      _ ->
        %{conn: nil}
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # 1. DSL → DataLayer: resource_to_query builds correct struct
  # ══════════════════════════════════════════════════════════════════════════

  describe "DSL → DataLayer: resource_to_query" do
    test "builds query struct with table from DSL" do
      query = DataLayer.resource_to_query(AshScylla.TestResourceWithIndexes, nil)
      assert %AshScylla.Query{} = query
      assert query.resource == AshScylla.TestResourceWithIndexes

      # The table is keyspace-qualified: `resource_to_query/2` resolves the
      # resource's `scylla { keyspace }` and qualifies the table with it so
      # the statement does not depend on the session's current keyspace.
      assert query.table == "ash_scylla_test.test_users"
    end

    test "builds query struct with repo from DSL" do
      query = DataLayer.resource_to_query(AshScylla.TestResourceWithIndexes, nil)
      assert query.repo == AshScylla.TestRepo
    end

    test "builds query struct with default empty collections" do
      query = DataLayer.resource_to_query(AshScylla.TestResourceWithIndexes, nil)
      assert query.filters == []
      assert query.sorts == []
      assert query.limit == nil
      assert query.select == nil
      assert query.tenant == nil
      assert query.context == %{}
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # 2. DSL → DataLayer: source/1 resolves table name
  # ══════════════════════════════════════════════════════════════════════════

  describe "DSL → DataLayer: source/1" do
    test "returns table name from DSL for resource with explicit table" do
      assert DataLayer.source(AshScylla.TestResourceWithIndexes) == "test_users"
    end

    test "falls back to underscored module name when no DSL table" do
      assert DataLayer.source(AshScylla.TestResource) == "test_resource"
    end

    test "caches the resolved table name" do
      first = DataLayer.source(AshScylla.TestResourceWithIndexes)
      second = DataLayer.source(AshScylla.TestResourceWithIndexes)
      assert first == second
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # 3. DataLayer → QueryBuilder: build_optimized_query generates valid CQL
  # ══════════════════════════════════════════════════════════════════════════

  describe "DataLayer → QueryBuilder: CQL generation" do
    test "generates SELECT with WHERE filter" do
      query = %AshScylla.Query{
        resource: AshScylla.TestResourceWithIndexes,
        repo: TestRepo,
        table: "users",
        filters: [%{operator: :eq, left: %{name: :status}, right: %{value: "active"}}],
        sorts: [],
        limit: nil,
        select: nil,
        tenant: nil
      }

      {:ok, {cql, params}} = QueryBuilder.build_optimized_query(query)
      assert cql =~ "SELECT * FROM users"
      assert cql =~ "WHERE"
      assert cql =~ "status = ?"
      assert params == ["active"]
    end

    test "generates SELECT with specific columns" do
      query = %AshScylla.Query{
        resource: AshScylla.TestResourceWithIndexes,
        repo: TestRepo,
        table: "users",
        filters: [],
        sorts: [],
        limit: nil,
        select: [:id, :name, :email],
        tenant: nil
      }

      {:ok, {cql, _params}} = QueryBuilder.build_optimized_query(query)
      assert cql =~ "SELECT id, name, email FROM users"
    end

    test "generates SELECT with LIMIT" do
      query = %AshScylla.Query{
        resource: AshScylla.TestResourceWithIndexes,
        repo: TestRepo,
        table: "users",
        filters: [],
        sorts: [],
        limit: 25,
        select: nil,
        tenant: nil
      }

      {:ok, {cql, params}} = QueryBuilder.build_optimized_query(query)
      assert cql =~ "LIMIT ?"
      assert {"int", 25} in params
    end

    test "generates SELECT with ORDER BY" do
      query = %AshScylla.Query{
        resource: AshScylla.TestResourceWithIndexes,
        repo: TestRepo,
        table: "users",
        filters: [],
        sorts: [%{field: :name, direction: :ASC}],
        limit: nil,
        select: nil,
        tenant: nil
      }

      {:ok, {cql, _params}} = QueryBuilder.build_optimized_query(query)
      assert cql =~ "ORDER BY"
      assert cql =~ "name ASC"
    end

    test "generates SELECT with combined filter + sort + limit" do
      query = %AshScylla.Query{
        resource: AshScylla.TestResourceWithIndexes,
        repo: TestRepo,
        table: "users",
        filters: [%{operator: :eq, left: %{name: :status}, right: %{value: "active"}}],
        sorts: [{:created_at, :desc}],
        limit: 10,
        select: [:id, :name],
        tenant: nil
      }

      {:ok, {cql, params}} = QueryBuilder.build_optimized_query(query)
      assert cql =~ "SELECT id, name FROM users"
      assert cql =~ "WHERE"
      # ScyllaDB does not support ORDER BY with secondary index scans;
      # status is a secondary-indexed column, so ORDER BY is stripped
      refute cql =~ "ORDER BY"
      assert cql =~ "LIMIT ?"
      assert "active" in params
      assert {"int", 10} in params

      # Test with a filter on a non-indexed column — ORDER BY should be preserved
      query_no_idx = %AshScylla.Query{
        resource: AshScylla.TestResourceWithIndexes,
        repo: TestRepo,
        table: "users",
        filters: [%{operator: :eq, left: %{name: :created_at}, right: %{value: "2024-01-01"}}],
        sorts: [{:created_at, :desc}],
        limit: 10,
        select: [:id, :name],
        tenant: nil
      }

      {:ok, {cql_no_idx, _}} = QueryBuilder.build_optimized_query(query_no_idx)
      assert cql_no_idx =~ "ORDER BY created_at desc"
    end

    test "generates SELECT with IN operator" do
      ids = Enum.map(1..3, fn _ -> uid() end)

      query = %AshScylla.Query{
        resource: AshScylla.TestResourceWithIndexes,
        repo: TestRepo,
        table: "users",
        filters: [%{operator: :in, left: %{name: :id}, right: %{value: ids}}],
        sorts: [],
        limit: nil,
        select: nil,
        tenant: nil
      }

      {:ok, {cql, params}} = QueryBuilder.build_optimized_query(query)
      assert cql =~ "IN"
      assert length(params) == 3
    end

    test "handles empty filters" do
      query = %AshScylla.Query{
        resource: AshScylla.TestResourceWithIndexes,
        repo: TestRepo,
        table: "users",
        filters: [],
        sorts: [],
        limit: nil,
        select: nil,
        tenant: nil
      }

      {:ok, {cql, _params}} = QueryBuilder.build_optimized_query(query)
      assert cql == "SELECT * FROM users"
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # 4. DataLayer → QueryBuilder: filter_to_cql conversion
  # ══════════════════════════════════════════════════════════════════════════

  describe "DataLayer → QueryBuilder: filter_to_cql" do
    test "converts equality filter" do
      {cql, [value]} =
        QueryBuilder.filter_to_cql!(
          %{
            operator: :eq,
            left: %{name: :status},
            right: %{value: "active"}
          },
          %MapSet{},
          %{}
        )

      assert cql == "status = ?"
      assert value == "active"
    end

    test "converts IN filter" do
      {cql, values} =
        QueryBuilder.filter_to_cql!(
          %{
            operator: :in,
            left: %{name: :id},
            right: %{value: ["a", "b", "c"]}
          },
          %MapSet{},
          %{}
        )

      assert cql =~ "IN (?, ?, ?)"
      assert values == ["a", "b", "c"]
    end

    test "converts AND filter" do
      filter = %{
        op: :and,
        left: %{operator: :eq, left: %{name: :status}, right: %{value: "active"}},
        right: %{operator: :eq, left: %{name: :age}, right: %{value: 25}}
      }

      {cql, _values} = QueryBuilder.filter_to_cql!(filter, %MapSet{}, %{})
      assert cql =~ "status"
      assert cql =~ "age"
    end

    test "converts OR filter" do
      filter = %{
        op: :or,
        left: %{operator: :eq, left: %{name: :status}, right: %{value: "active"}},
        right: %{operator: :eq, left: %{name: :status}, right: %{value: "inactive"}}
      }

      {cql, _values} = QueryBuilder.filter_to_cql!(filter, %MapSet{}, %{})
      assert cql =~ "IN"
    end

    test "handles empty expressions" do
      assert QueryBuilder.filter_to_cql(:unknown, %MapSet{}, %{}) == {"?", [:unknown]}
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # 5. QueryBuilder: keyset pagination
  # ══════════════════════════════════════════════════════════════════════════

  describe "QueryBuilder: keyset pagination" do
    test "builds keyset clause with single partition key" do
      {clause, params} =
        QueryBuilder.build_keyset_clause(%{
          partition_keys: [:id],
          values: ["uuid-1"],
          direction: :after
        })

      assert clause =~ "TOKEN(id) > TOKEN(?)"
      assert params == ["uuid-1"]
    end

    test "builds keyset clause for composite partition keys" do
      {clause, params} =
        QueryBuilder.build_keyset_clause(%{
          partition_keys: [:org_id, :id],
          values: ["org-1", "uuid-1"]
        })

      assert clause =~ "TOKEN(org_id, id) > TOKEN(?, ?)"
      assert params == ["org-1", "uuid-1"]
    end

    test "builds keyset clause with before direction" do
      {clause, _params} =
        QueryBuilder.build_keyset_clause(%{
          partition_keys: [:id],
          values: ["uuid-1"],
          direction: :before
        })

      assert clause =~ "TOKEN(id) < TOKEN(?)"
    end
  end

  describe "full pipeline test" do
    test "integration: DSL → DataLayer → QueryBuilder → Xandra → ScyllaDB", context do
      conn = Map.get(context, :conn)

      id = uid()

      # 1. DSL → DataLayer: the resource's `scylla` block supplies the table
      #    and the keyspace it lives in.
      query = DataLayer.resource_to_query(AshScylla.TestResourceWithIndexes, nil)
      assert query.table == "ash_scylla_test.test_users"

      # 2. DataLayer → QueryBuilder: a filter on an indexed column becomes a
      #    parameterised WHERE clause.
      {:ok, {cql, params}} =
        QueryBuilder.build_optimized_query(%{
          query
          | filters: [
              %{left: %{name: :email}, operator: :eq, right: %{value: "pipeline@example.com"}}
            ]
        })

      assert cql =~ "SELECT"
      assert cql =~ "FROM ash_scylla_test.test_users"
      assert cql =~ "WHERE"
      assert cql =~ "email = ?"
      refute cql =~ "pipeline@example.com", "value must be bound, not inlined"

      # 3. QueryBuilder → Xandra → ScyllaDB: insert then read back.
      {:ok, uuid_bin} = AshScylla.DataLayer.Types.uuid_string_to_binary(id)

      Xandra.execute!(
        conn,
        "INSERT INTO ash_scylla_test.test_users (id, name, email, age, status) VALUES (?, ?, ?, ?, ?)",
        [
          {"uuid", uuid_bin},
          {"text", "Pipeline User"},
          {"text", "pipeline@example.com"},
          {"int", 33},
          {"text", "active"}
        ]
      )

      # The QueryBuilder emits raw values; the connection layer is what
      # annotates them with their CQL types before they reach Xandra.
      {:ok, %Xandra.Page{content: content}} =
        Xandra.execute(conn, cql, AshScylla.Connection.typed_params(params))

      # A simple (unprepared) query returns positional rows.
      assert [row] = content
      assert "pipeline@example.com" in row
      assert "Pipeline User" in row
    end
  end
end
