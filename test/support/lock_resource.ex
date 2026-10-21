defmodule AshScylla.LockResource do
  @moduledoc """
  A resource used by the changeset-filter edge cases.

  It lives in `test/support/` rather than in the test file itself because an
  Ash resource defined in an `.exs` file does not get Spark's persisted DSL
  configuration.
  """

  use Ash.Resource,
    domain: AshScylla.LockDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TestRepo)
    table("lock_items")
    keyspace("ash_scylla_lock_test")
    consistency(:one)
  end

  attributes do
    # A composite primary key: `id` is the partition key and `version` a
    # clustering column. CQL only allows the primary key columns in the WHERE
    # clause of a write, so a conditional write has to be expressed on one of
    # them.
    attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)

    attribute(:version, :integer,
      primary_key?: true,
      allow_nil?: false,
      public?: true,
      writable?: true,
      default: 0
    )

    attribute(:name, :string, public?: true, allow_nil?: true)
  end

  actions do
    defaults([:create, :read, :update, :destroy])
  end
end

defmodule AshScylla.LockDomain do
  @moduledoc false

  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshScylla.LockResource)
  end
end
