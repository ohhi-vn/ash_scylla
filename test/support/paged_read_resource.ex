defmodule AshScylla.PagedReadRepo do
  @moduledoc """
  A repo whose connection is started with a small page size, so that a read
  whose result spans several server pages can be observed.

  It lives in `test/support/` rather than in the test file itself because a
  resource defined in an `.exs` file does not get Spark's persisted DSL
  configuration.
  """

  use AshScylla.Repo, otp_app: :ash_scylla
end

defmodule AshScylla.PagedReadResource do
  @moduledoc """
  A resource used by the read-completeness edge cases.

  It is bound to `AshScylla.PagedReadRepo`, whose connection is started with a
  page size of five rows — so a read of twelve rows has to follow more than
  one server page.
  """

  use Ash.Resource,
    domain: AshScylla.PagedReadDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.PagedReadRepo)
    table("paged_read_items")
    keyspace("ash_scylla_paged_read_test")
    consistency(:one)
  end

  attributes do
    attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)
    attribute(:seq, :integer, public?: true)
  end

  actions do
    create :create do
      accept([:id, :seq])
    end

    defaults([:read, :destroy])
  end
end

defmodule AshScylla.PagedReadDomain do
  @moduledoc false

  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.PagedReadResource)
  end
end
