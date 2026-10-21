defmodule AshScylla.CollectionResource do
  @moduledoc """
  A resource with collection and nullable attributes, used by the empty and
  null edge cases.

  It lives in `test/support/` rather than in the test file itself because an
  Ash resource defined in an `.exs` file does not get Spark's persisted DSL
  configuration.
  """

  use Ash.Resource,
    domain: AshScylla.CollectionDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TestRepo)
    table("collection_items")
    keyspace("ash_scylla_collection_test")
    consistency(:one)
  end

  attributes do
    attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)

    # An optional attribute that is left unset.
    attribute(:note, :string, public?: true)

    # A list attribute that can be empty or hold a null element.
    attribute(:tags, {:array, :string}, public?: true, default: [])
  end

  actions do
    create :create do
      accept([:id, :note, :tags])
    end

    defaults([:read, :update, :destroy])
  end
end

defmodule AshScylla.CollectionDomain do
  @moduledoc false

  use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

  resources do
    resource(AshScylla.CollectionResource)
  end
end
