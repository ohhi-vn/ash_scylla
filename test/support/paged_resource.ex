defmodule AshScylla.PagedResource do
  @moduledoc """
  A resource with a composite primary key, used by the pagination edge cases.

  The physical table is `PRIMARY KEY ((bucket), seq)`: `bucket` is the
  partition key and `seq` the clustering column. The keyset pagination of the
  data layer compares the clustering column within the partition, so a table
  of this shape exercises the interesting path.

  It lives in `test/support/` rather than in the test file itself because an
  Ash resource defined in an `.exs` file does not get Spark's persisted DSL
  configuration.
  """

  use Ash.Resource,
    domain: AshScylla.PagedDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TestRepo)
    table("paged_items")
    keyspace("ash_scylla_paged_test")
    consistency(:one)
    partition_key(:bucket)
    clustering_key(:seq)
  end

  attributes do
    attribute(:bucket, :string,
      primary_key?: true,
      allow_nil?: false,
      public?: true,
      writable?: true
    )

    attribute(:seq, :integer,
      primary_key?: true,
      allow_nil?: false,
      public?: true,
      writable?: true
    )

    attribute(:name, :string, public?: true)
  end

  actions do
    create :create do
      accept([:bucket, :seq, :name])
    end

    read :read do
      pagination(keyset?: true, offset?: false)
    end

    defaults([:update, :destroy])
  end
end

defmodule AshScylla.PagedDomain do
  @moduledoc false

  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshScylla.PagedResource)
  end
end
