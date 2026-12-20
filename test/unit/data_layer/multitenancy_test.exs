defmodule AshScylla.DataLayer.MultitenancyTest do
  @moduledoc """
  Regression tests for the keyspace-per-tenant multitenancy resource.

  Covers the queries that the removed multitenancy/keyspace probe printed so
  the behavior stays pinned: the DSL declaration, the effective strategy, and
  the tenant-qualified table name.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.Dsl

  defmodule ContextTenantResource do
    @moduledoc false
    use Ash.Resource, domain: nil, data_layer: AshScylla.DataLayer

    multitenancy do
      strategy(:context)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule AttributeTenantResource do
    @moduledoc false
    use Ash.Resource, domain: nil, data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      table("attr_tenant")
      multitenancy(strategy: :attribute, attribute: :org_id)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:org_id, :string, public?: true)
    end

    actions do
      defaults([:read])
    end
  end

  @resource AshScylla.KeyspaceTenantResource

  describe "keyspace multitenancy" do
    test "the scylla DSL declares the keyspace strategy and prefix" do
      assert %{strategy: :keyspace, keyspace_prefix: "tenant_", attribute: nil} =
               Dsl.multitenancy(@resource)
    end

    test "effective_multitenancy_strategy reports the keyspace strategy" do
      assert DataLayer.effective_multitenancy_strategy(@resource) == :keyspace
    end

    test "qualified_table uses the tenant keyspace with the declared prefix" do
      assert DataLayer.qualified_table(@resource, nil, "org_one") ==
               "tenant_org_one.keyspace_tenant_items"
    end

    test "qualified_table falls back to the configured repo keyspace without a tenant" do
      assert DataLayer.qualified_table(@resource, nil) ==
               "ash_scylla_dev.keyspace_tenant_items"
    end
  end

  describe "set_tenant/3" do
    test "a nil resource stores the tenant as-is" do
      query = %AshScylla.Query{resource: nil, table: "items"}

      assert {:ok, query} = DataLayer.set_tenant(nil, query, "org_one")
      assert query.tenant == "org_one"
    end

    test "the keyspace strategy moves the tenant into the table and context" do
      query = %AshScylla.Query{resource: @resource, table: "keyspace_tenant_items"}

      assert {:ok, query} = DataLayer.set_tenant(@resource, query, "org_one")
      assert query.tenant == "org_one"
      assert query.table == "tenant_org_one.keyspace_tenant_items"
      assert query.context[:tenant] == "org_one"
    end

    test "the context strategy records the tenant in the context" do
      query = %AshScylla.Query{resource: ContextTenantResource, table: "items", context: %{}}

      assert {:ok, query} = DataLayer.set_tenant(ContextTenantResource, query, "org_one")
      assert query.tenant == "org_one"
      assert query.context[:tenant] == "org_one"
    end

    test "the attribute strategy filters on the tenant attribute" do
      query = %AshScylla.Query{resource: AttributeTenantResource, table: "items"}

      assert {:ok, query} = DataLayer.set_tenant(AttributeTenantResource, query, "org_one")
      assert [%{name: :org_id, op: :eq, right: %{value: "org_one"}}] = query.filters
    end
  end

  describe "set_context/3" do
    test "a keyspace tenant in the context selects the tenant keyspace" do
      query = %AshScylla.Query{resource: @resource, table: "keyspace_tenant_items"}

      assert {:ok, query} =
               DataLayer.set_context(@resource, query, %{private: %{tenant: "org_one"}})

      assert query.tenant == "org_one"
      assert query.table == "tenant_org_one.keyspace_tenant_items"
    end

    test "a single group_by value is wrapped into a list" do
      query = %AshScylla.Query{resource: AshScylla.TestResource, table: "items"}

      assert {:ok, query} =
               DataLayer.set_context(AshScylla.TestResource, query, %{group_by: :status})

      assert query.group_by == [:status]
    end
  end

  describe "multitenancy_attribute/1" do
    test "reads the attribute declared in the scylla block" do
      assert DataLayer.multitenancy_attribute(AttributeTenantResource) == :org_id
    end
  end
end
