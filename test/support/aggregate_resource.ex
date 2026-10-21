defmodule AshScylla.AggregateResource do
  @moduledoc """
  A resource used by the aggregate edge cases.

  It carries a numeric field (to aggregate over) and a partition key (to group
  by). CQL only allows a `GROUP BY` over the primary key columns, so the column
  an aggregate read groups by has to be one of them.

  It lives in `test/support/` rather than in the test file itself because an
  Ash resource defined in an `.exs` file does not get Spark's persisted DSL
  configuration.
  """

  use Ash.Resource,
    domain: AshScylla.AggregateDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TestRepo)
    table("aggregate_items")
    keyspace("ash_scylla_aggregate_test")
    consistency(:one)
    secondary_index(:amount)
  end

  attributes do
    # The partition key.
    attribute(:bucket, :string,
      primary_key?: true,
      allow_nil?: false,
      public?: true,
      writable?: true
    )

    # A clustering column: the rows of a partition are ordered by it.
    attribute(:seq, :integer,
      primary_key?: true,
      allow_nil?: false,
      public?: true,
      writable?: true
    )

    attribute(:amount, :float, public?: true)
  end

  actions do
    create :create do
      accept([:bucket, :seq, :amount])
    end

    defaults([:read, :destroy])
  end
end

defmodule AshScylla.AggregateDomain do
  @moduledoc false

  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.AggregateResource)
  end
end
