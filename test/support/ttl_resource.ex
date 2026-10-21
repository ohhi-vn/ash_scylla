defmodule AshScylla.TtlResource do
  @moduledoc """
  A resource whose writes carry a declared time-to-live.

  It lives in `test/support/` rather than in the test file itself because an
  Ash resource defined in an `.exs` file does not get Spark's persisted DSL
  configuration.
  """

  use Ash.Resource,
    domain: AshScylla.TtlDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TestRepo)
    table("ttl_items")
    keyspace("ash_scylla_ttl_test")
    consistency(:one)
    ttl(3)
  end

  attributes do
    attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)
    attribute(:name, :string, public?: true)
  end

  actions do
    create :create do
      accept([:id, :name])
    end

    update :update do
      accept([:name])
    end

    defaults([:read, :destroy])
  end
end

defmodule AshScylla.TtlDomain do
  @moduledoc false

  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.TtlResource)
  end
end
