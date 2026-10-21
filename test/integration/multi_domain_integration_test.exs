defmodule AshScylla.MultiDomainIntegrationTest do
  @moduledoc """
  Integration tests for multi-domain scenarios against a real ScyllaDB instance.

  Two domains (`DomainA` / `DomainB`) map resources with the SAME table name
  (`md_users`) to DIFFERENT keyspaces (`ash_scylla_md_a` / `ash_scylla_md_b`),
  both using `AshScylla.TestRepo`. Verifies that:

  1. `DataLayer.resource_to_query/2` qualifies tables with the correct
     per-domain keyspace.
  2. CQL built by `QueryBuilder` targets the correct keyspace.
  3. Data written through one domain is physically isolated from the other.

  Tagged `:integration` and excluded from default test runs.
  """

  use ExUnit.Case, async: false

  require Logger

  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.QueryBuilder
  alias AshScylla.ScyllaContainer, warn: false
  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached. The
  # reason is evaluated when this module is loaded, which is after
  # `test/test_helper.exs` has run, so the reachability probe is already
  # memoised.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()
  @keyspace_a "ash_scylla_md_a"
  @keyspace_b "ash_scylla_md_b"
  @keyspace_c "ash_scylla_md_c"
  @table "md_users"

  # ── Domains under test ─────────────────────────────────────────────────────

  defmodule DomainA do
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

    resources do
      resource(AshScylla.MultiDomainIntegrationTest.ResourceA)
    end
  end

  defmodule DomainB do
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

    resources do
      resource(AshScylla.MultiDomainIntegrationTest.ResourceB)
    end
  end

  # A second repository, with its own connection pool and its own keyspace.
  defmodule SecondRepo do
    use AshScylla.Repo, otp_app: :ash_scylla
  end

  defmodule DomainC do
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

    resources do
      resource(AshScylla.MultiDomainIntegrationTest.ResourceC)
    end
  end

  # A resource of a third domain, served by the second repository. Its
  # keyspace is the one the repository is configured with.
  defmodule ResourceC do
    use Ash.Resource,
      domain: AshScylla.MultiDomainIntegrationTest.DomainC,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.MultiDomainIntegrationTest.SecondRepo)
      table("md_users")
      consistency(:one)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
      attribute(:email, :string, public?: true)
      attribute(:score, :integer, public?: true)
    end

    actions do
      defaults([:create, :read, :update, :destroy])
    end
  end

  # ── Resources: same table, different domain + keyspace ────────────────────

  defmodule ResourceA do
    use Ash.Resource,
      domain: AshScylla.MultiDomainIntegrationTest.DomainA,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.TestRepo)
      table("md_users")
      keyspace("ash_scylla_md_a")
      consistency(:one)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
      attribute(:email, :string, public?: true)
      attribute(:score, :integer, public?: true)
    end

    actions do
      defaults([:create, :read, :update, :destroy])
    end
  end

  defmodule ResourceB do
    use Ash.Resource,
      domain: AshScylla.MultiDomainIntegrationTest.DomainB,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.TestRepo)
      table("md_users")
      keyspace("ash_scylla_md_b")
      consistency(:one)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
      attribute(:email, :string, public?: true)
      attribute(:score, :integer, public?: true)
    end

    actions do
      defaults([:create, :read, :update, :destroy])
    end
  end

  # ── Connection helpers ────────────────────────────────────────────────────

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

  defp connect_with_retry(host, port, retries \\ 20) do
    case Xandra.start_link(nodes: ["#{host}:#{port}"], connect_timeout: 15_000) do
      {:ok, conn} ->
        case wait_for_cql(conn, 15) do
          :ok ->
            conn

          {:error, _} when retries > 0 ->
            Xandra.stop(conn)
            Process.sleep(5_000)
            connect_with_retry(host, port, retries - 1)

          {:error, reason} ->
            Xandra.stop(conn)
            raise "ScyllaDB not ready: #{inspect(reason)}"
        end

      {:error, _} when retries > 0 ->
        Process.sleep(5_000)
        connect_with_retry(host, port, retries - 1)

      {:error, reason} ->
        raise "Failed to connect to ScyllaDB: #{inspect(reason)}"
    end
  end

  defp wait_for_cql(conn, retries) do
    case Xandra.execute(conn, "SELECT now() FROM system.local", [],
           timeout: 5_000,
           consistency: :one
         ) do
      {:ok, _} ->
        :ok

      {:error, _} when retries > 0 ->
        Process.sleep(1_000)
        wait_for_cql(conn, retries - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drop_keyspace(conn, keyspace) do
    # The keyspaces are dropped and recreated so the table definition always
    # matches the current DDL in this file — `CREATE TABLE IF NOT EXISTS`
    # would otherwise keep a stale column type from a previous run.
    Xandra.execute(conn, "DROP KEYSPACE IF EXISTS #{keyspace}")
  end

  defp create_keyspace(conn, keyspace) do
    Xandra.execute(
      conn,
      "CREATE KEYSPACE IF NOT EXISTS #{keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
    )
  end

  defp create_table(conn, keyspace) do
    # `score` is declared as `:integer`, which the data layer maps to BIGINT
    # (see `AshScylla.DataLayer.Types.cql_type_mapping/0`). The column type
    # here has to match, or the 8-byte value the data layer binds is
    # rejected by the server for an INT column.
    Xandra.execute(
      conn,
      "CREATE TABLE IF NOT EXISTS #{keyspace}.#{@table} (id UUID PRIMARY KEY, name TEXT, email TEXT, score BIGINT)"
    )
  end

  defp truncate_tables(conn) do
    for ks <- [@keyspace_a, @keyspace_b, @keyspace_c] do
      Xandra.execute(conn, "TRUNCATE #{ks}.#{@table}")
    end
  end

  defp count_rows(conn, keyspace) do
    {:ok, page} = Xandra.execute(conn, "SELECT COUNT(*) FROM #{keyspace}.#{@table}")
    [[count]] = page.content
    count
  end

  # ── Setup ──────────────────────────────────────────────────────────────────

  setup_all do
    if direct_connect?() do
      host = direct_host()
      port = direct_port()
      conn = connect_with_retry(host, port)

      drop_keyspace(conn, @keyspace_a)
      drop_keyspace(conn, @keyspace_b)
      drop_keyspace(conn, @keyspace_c)
      create_keyspace(conn, @keyspace_a)
      create_keyspace(conn, @keyspace_b)
      create_keyspace(conn, @keyspace_c)
      create_table(conn, @keyspace_a)
      create_table(conn, @keyspace_b)
      create_table(conn, @keyspace_c)

      start_test_repo(host, port)
      start_second_repo(host, port)

      on_exit(fn ->
        Xandra.stop(conn)
        # The connection may already be gone — stopping it is best effort.
        try do
          AshScylla.Connection.stop(AshScylla.TestRepo)
        catch
          :exit, _reason -> :ok
        rescue
          _error -> :ok
        end
      end)

      %{conn: conn}
    else
      case AshScylla.Test.ContainerEngine.ensure_running() do
        :ok ->
          case ScyllaContainer.start(
                 ScyllaContainer.new()
                 |> ScyllaContainer.with_image("scylladb/scylla:5.4")
                 |> ScyllaContainer.with_wait_timeout(120_000)
               ) do
            {:ok, container} ->
              host = ScyllaContainer.host(container)
              port = ScyllaContainer.port(container)
              conn = connect_with_retry(host, port)

              drop_keyspace(conn, @keyspace_a)
              drop_keyspace(conn, @keyspace_b)
              create_keyspace(conn, @keyspace_a)
              create_keyspace(conn, @keyspace_b)
              create_table(conn, @keyspace_a)
              create_table(conn, @keyspace_b)

              start_test_repo(host, port)

              # The connection is kept alive for the duration of the suite:
              # the per-test setup truncates the tables through it, and the
              # database-backed tests need it. It is closed in `on_exit`.
              on_exit(fn ->
                Xandra.stop(conn)
                ScyllaContainer.stop(container.container_id)
                # The connection may already be gone — stopping it is best effort.
                try do
                  # The connection may already be gone — stopping it is best effort.
                  try do
                    AshScylla.Connection.stop(AshScylla.TestRepo)
                  catch
                    :exit, _reason -> :ok
                  rescue
                    _error -> :ok
                  end
                catch
                  :exit, _reason -> :ok
                rescue
                  _error -> :ok
                end
              end)

              %{conn: conn}

            {:error, reason} ->
              Logger.warning("Failed to start ScyllaDB container: #{inspect(reason)}")
              %{conn: nil}
          end

        {:error, _} ->
          %{conn: nil}
      end
    end
  end

  defp start_test_repo(host, port) do
    case AshScylla.Connection.start_link(
           name: AshScylla.TestRepo,
           nodes: ["#{host}:#{port}"],
           keyspace: @keyspace_a,
           connect_timeout: 15_000
         ) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end

  # The second repository runs on its own connection pool, against its own
  # keyspace.
  defp start_second_repo(host, port) do
    Application.put_env(:ash_scylla, SecondRepo,
      nodes: ["#{host}:#{port}"],
      keyspace: @keyspace_c,
      connect_timeout: 15_000
    )

    case AshScylla.Connection.start_link(
           name: SecondRepo,
           nodes: ["#{host}:#{port}"],
           keyspace: @keyspace_c,
           connect_timeout: 15_000
         ) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end

  setup %{conn: conn} do
    # A missing connection at this point means the harness failed to bring a
    # database up (the "no database at all" case is handled by the module's
    # `:skip` tag). Fail loudly rather than letting the tests run against a
    # `nil` connection.
    AshScylla.Test.Database.require!(conn)
    truncate_tables(conn)
    :ok
  end

  defp changeset(attrs), do: %Ash.Changeset{attributes: attrs}

  # ══════════════════════════════════════════════════════════════════════════
  # Multi-domain tests
  # ══════════════════════════════════════════════════════════════════════════

  describe "per-domain query construction" do
    test "resource_to_query/2 qualifies tables with the correct domain keyspace" do
      query_a = DataLayer.resource_to_query(ResourceA, DomainA)
      assert query_a.repo == AshScylla.TestRepo
      assert query_a.table == "#{@keyspace_a}.#{@table}"

      query_b = DataLayer.resource_to_query(ResourceB, DomainB)
      assert query_b.repo == AshScylla.TestRepo
      assert query_b.table == "#{@keyspace_b}.#{@table}"

      refute query_a.table == query_b.table
    end

    test "QueryBuilder CQL targets the correct keyspace per domain" do
      {:ok, {cql_a, _}} =
        ResourceA
        |> DataLayer.resource_to_query(DomainA)
        |> QueryBuilder.build_optimized_query()

      assert cql_a =~ "FROM #{@keyspace_a}.#{@table}"
      refute cql_a =~ @keyspace_b

      {:ok, {cql_b, _}} =
        ResourceB
        |> DataLayer.resource_to_query(DomainB)
        |> QueryBuilder.build_optimized_query()

      assert cql_b =~ "FROM #{@keyspace_b}.#{@table}"
      refute cql_b =~ @keyspace_a
    end
  end

  describe "data isolation across domains" do
    test "data written through one domain is not visible through the other", %{conn: conn} do
      assert {:ok, _record} =
               DataLayer.create(
                 ResourceA,
                 changeset(%{name: "Ada", email: "ada@example.com", score: 10})
               )

      {:ok, rows_a} =
        DataLayer.run_query(DataLayer.resource_to_query(ResourceA, DomainA), ResourceA)

      assert length(rows_a) == 1

      {:ok, rows_b} =
        DataLayer.run_query(DataLayer.resource_to_query(ResourceB, DomainB), ResourceB)

      assert rows_b == []

      # Physically, the row only exists in keyspace A.
      assert count_rows(conn, @keyspace_a) == 1
      assert count_rows(conn, @keyspace_b) == 0
    end

    test "two repositories on separate connection pools stay isolated", %{conn: conn} do
      # The third domain is served by the second repository, which has its own
      # connection pool and its own keyspace.
      query_c = DataLayer.resource_to_query(ResourceC, DomainC)
      assert query_c.repo == SecondRepo
      assert query_c.table == "#{@keyspace_c}.#{@table}"

      assert {:ok, _record} =
               DataLayer.create(ResourceC, changeset(%{name: "Cleo", email: "cleo@example.com"}))

      assert {:ok, rows_c} = DataLayer.run_query(query_c, ResourceC)
      assert length(rows_c) == 1

      # The other domains do not see the row, and the repositories are
      # independent of each other.
      {:ok, rows_a} =
        DataLayer.run_query(DataLayer.resource_to_query(ResourceA, DomainA), ResourceA)

      assert rows_a == []

      assert count_rows(conn, @keyspace_c) == 1
      assert count_rows(conn, @keyspace_a) == 0
    end

    test "each domain's CRUD is independent", %{conn: conn} do
      assert {:ok, record_a} =
               DataLayer.create(
                 ResourceA,
                 changeset(%{name: "Ada", email: "ada@example.com", score: 10})
               )

      assert {:ok, record_b} =
               DataLayer.create(
                 ResourceB,
                 changeset(%{name: "Bob", email: "bob@example.com", score: 20})
               )

      refute record_a.id == record_b.id

      # Both records exist, each retrievable through its own domain.
      {:ok, rows_a} =
        DataLayer.run_query(DataLayer.resource_to_query(ResourceA, DomainA), ResourceA)

      {:ok, rows_b} =
        DataLayer.run_query(DataLayer.resource_to_query(ResourceB, DomainB), ResourceB)

      assert length(rows_a) == 1
      assert length(rows_b) == 1

      # Destroy through domain B does not touch domain A's data.
      assert :ok = DataLayer.destroy(ResourceB, %Ash.Changeset{attributes: %{id: record_b.id}})

      assert count_rows(conn, @keyspace_b) == 0
      assert count_rows(conn, @keyspace_a) == 1
    end
  end
end
