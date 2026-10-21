defmodule AshScylla.TimeoutRepo do
  @moduledoc """
  A repo whose statements are given a timeout of one millisecond, so that a
  statement which exceeds the configured timeout can be observed.

  It lives in `test/support/` rather than in the test file itself because a
  resource defined in an `.exs` file does not get Spark's persisted DSL
  configuration.
  """

  use AshScylla.Repo, otp_app: :ash_scylla
end

defmodule AshScylla.TimeoutResource do
  @moduledoc """
  A resource bound to `AshScylla.TimeoutRepo`.
  """

  use Ash.Resource,
    domain: AshScylla.TimeoutDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TimeoutRepo)
    table("timeout_items")
    keyspace("ash_scylla_timeout_test")
  end

  attributes do
    attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)
    attribute(:name, :string, public?: true)
  end

  actions do
    create :create do
      accept([:id, :name])
    end

    defaults([:read])
  end
end

defmodule AshScylla.TimeoutDomain do
  @moduledoc false

  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.TimeoutResource)
  end
end
