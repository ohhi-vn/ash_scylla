defmodule AshScylla.DataLayer.MultiDomainTest.DomainA do
  @moduledoc false
  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.DataLayer.MultiDomainTest.DomainA.Stats)
  end
end

defmodule AshScylla.DataLayer.MultiDomainTest.DomainB do
  @moduledoc false
  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.DataLayer.MultiDomainTest.DomainB.Stats)
  end
end

defmodule AshScylla.DataLayer.MultiDomainTest.DomainA.Stats do
  @moduledoc false
  use Ash.Resource,
    domain: AshScylla.DataLayer.MultiDomainTest.DomainA,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl

  scylla do
    repo(AshScylla.TestRepo)
    keyspace("ash_scylla_test")
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    defaults([:create, :read, :update, :destroy])
  end
end

defmodule AshScylla.DataLayer.MultiDomainTest.DomainB.Stats do
  @moduledoc false
  use Ash.Resource,
    domain: AshScylla.DataLayer.MultiDomainTest.DomainB,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl

  scylla do
    repo(AshScylla.TestRepo)
    keyspace("ash_scylla_second_test")
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    defaults([:create, :read, :update, :destroy])
  end
end

defmodule AshScylla.DataLayer.MultiDomainTest.RepoResolutionDomain do
  @moduledoc false
  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.DataLayer.MultiDomainTest.RepoResolutionDomain.DeclaresRepo)
  end
end

defmodule AshScylla.DataLayer.MultiDomainTest.RepoResolutionDomain.DeclaresRepo do
  @moduledoc false

  use Ash.Resource,
    domain: AshScylla.DataLayer.MultiDomainTest.RepoResolutionDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl

  scylla do
    repo(AshScylla.TestRepo)
    keyspace("ash_scylla_test")
  end

  attributes do
    uuid_primary_key(:id)
  end

  actions do
    defaults([:create, :read])
  end
end
