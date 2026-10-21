defmodule AshScylla.TenantDomain do
  @moduledoc """
  The domain of the tenant-isolation resources.
  """

  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.TenantResource)
  end
end

defmodule AshScylla.TenantResource do
  @moduledoc """
  A resource that isolates its rows by an attribute.

  The `org_id` attribute is the multitenancy attribute: a read made under a
  tenant only sees the rows of that tenant, and a write made under a tenant
  records that tenant in the row.
  """

  use Ash.Resource,
    domain: AshScylla.TenantDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TestRepo)
    table("tenant_items")
    keyspace("ash_scylla_tenant_test")
    consistency(:one)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:org_id)
  end

  attributes do
    attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)

    # The multitenancy attribute is the partition key of the table: the rows
    # of a tenant live in a partition of their own.
    attribute(:org_id, :string,
      primary_key?: true,
      allow_nil?: false,
      public?: true,
      writable?: true
    )

    attribute(:name, :string, public?: true)
  end

  actions do
    create :create do
      accept([:id, :name])
    end

    defaults([:read, :destroy])
  end
end

defmodule AshScylla.KeyspaceTenantDomain do
  @moduledoc """
  The domain of the keyspace-per-tenant resource.
  """

  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.KeyspaceTenantResource)
  end
end

defmodule AshScylla.KeyspaceTenantResource do
  @moduledoc """
  A resource whose tenants are separated by keyspace.

  The tenant selects the keyspace the statements are issued against, so the
  rows of one tenant are not visible to another.
  """

  use Ash.Resource,
    domain: AshScylla.KeyspaceTenantDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TestRepo)
    table("keyspace_tenant_items")
    consistency(:one)

    multitenancy(strategy: :keyspace, keyspace_prefix: "tenant_")
  end

  attributes do
    attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)
    attribute(:name, :string, public?: true)
  end

  actions do
    create :create do
      accept([:id, :name])
    end

    defaults([:read, :destroy])
  end
end
