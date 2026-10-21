defmodule AshScylla.EdgeCases.TenantIsolationTest do
  @moduledoc """
  Tenant isolation.

  A resource that isolates its rows by an attribute only returns the rows of
  the tenant the request is made under, and a write under a tenant records
  that tenant in the row. A resource whose tenants are separated by keyspace
  issues its statements against the keyspace of the tenant.
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias AshScylla.KeyspaceTenantResource
  alias AshScylla.TenantResource

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @attribute_keyspace "ash_scylla_tenant_test"
  @attribute_table "tenant_items"

  setup do
    conn = connect()

    if conn do
      Xandra.execute(
        conn,
        "CREATE KEYSPACE IF NOT EXISTS #{@attribute_keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
      )

      Xandra.execute(conn, "DROP TABLE IF EXISTS #{@attribute_keyspace}.#{@attribute_table}")

      Xandra.execute(
        conn,
        "CREATE TABLE IF NOT EXISTS #{@attribute_keyspace}.#{@attribute_table} (id UUID, org_id TEXT, name TEXT, PRIMARY KEY ((org_id), id))"
      )

      Xandra.execute(conn, "TRUNCATE #{@attribute_keyspace}.#{@attribute_table}")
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
           keyspace: @attribute_keyspace,
           connect_timeout: 15_000
         ) do
      {:ok, _pid} -> true
      {:error, {:already_started, _pid}} -> false
      {:error, _reason} -> false
    end
  end

  defp create(resource, tenant, attrs) do
    resource
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.Changeset.set_tenant(tenant)
    |> Ash.create()
  end

  defp read(resource, tenant) do
    resource
    |> Ash.Query.for_read(:read, %{})
    |> Ash.Query.set_tenant(tenant)
    |> Ash.read!()
  end

  describe "a resource that isolates its rows by an attribute" do
    test "a write under a tenant records the tenant in the row" do
      assert {:ok, record} =
               create(TenantResource, "org-1", %{id: Ash.UUID.generate(), name: "row"})

      assert record.org_id == "org-1"
    end

    test "a read under a tenant returns the rows of that tenant" do
      {:ok, _one} = create(TenantResource, "org-1", %{id: Ash.UUID.generate(), name: "one"})
      {:ok, _two} = create(TenantResource, "org-2", %{id: Ash.UUID.generate(), name: "two"})

      records = read(TenantResource, "org-1")

      assert length(records) == 1
      assert hd(records).name == "one"
    end

    test "a read under another tenant does not return the row" do
      {:ok, _one} = create(TenantResource, "org-1", %{id: Ash.UUID.generate(), name: "one"})

      assert read(TenantResource, "org-2") == []
    end
  end

  describe "a resource whose tenants are separated by keyspace" do
    # The tenant selects the keyspace, so it has to be a valid keyspace name.
    @tenant_one "org_one"
    @tenant_two "org_two"

    setup do
      conn = connect()

      for tenant <- [@tenant_one, @tenant_two] do
        keyspace = "tenant_#{tenant}"

        Xandra.execute(
          conn,
          "CREATE KEYSPACE IF NOT EXISTS #{keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
        )

        Xandra.execute(conn, "DROP TABLE IF EXISTS #{keyspace}.keyspace_tenant_items")

        Xandra.execute(
          conn,
          "CREATE TABLE IF NOT EXISTS #{keyspace}.keyspace_tenant_items (id UUID, name TEXT, PRIMARY KEY (id))"
        )

        Xandra.execute(conn, "TRUNCATE #{keyspace}.keyspace_tenant_items")
      end

      :ok
    end

    test "a read under a tenant targets the keyspace of that tenant" do
      {:ok, _one} =
        create(KeyspaceTenantResource, @tenant_one, %{id: Ash.UUID.generate(), name: "one"})

      records = read(KeyspaceTenantResource, @tenant_one)

      assert length(records) == 1
      assert hd(records).name == "one"
    end

    test "a read under another tenant does not return the row" do
      {:ok, _one} =
        create(KeyspaceTenantResource, @tenant_one, %{id: Ash.UUID.generate(), name: "one"})

      assert read(KeyspaceTenantResource, @tenant_two) == []
    end
  end
end
