defmodule AshScylla.ThirdTestDomain do
  @moduledoc """
  A domain whose repository is configured in the application environment.

  The resource it hosts declares no repository of its own, so the repository
  it is bound to is the one configured for the domain:

      config :ash_scylla, AshScylla.ThirdTestDomain, repo: MyApp.Repo
  """

  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.ThirdTestDomain.Resource)
  end
end

defmodule AshScylla.ThirdTestDomain.Resource do
  @moduledoc """
  A resource that declares no repository of its own.
  """

  use Ash.Resource,
    domain: AshScylla.ThirdTestDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    table("third_domain_resources")
    keyspace("ash_scylla_third_test")
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    defaults([:create, :read, :update, :destroy])
  end
end
