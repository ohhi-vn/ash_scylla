defmodule AshScylla.TextResource do
  @moduledoc """
  A resource for the text-encoding edge cases.

  It lives in `test/support/` rather than in the test file itself because an
  Ash resource defined in an `.exs` file does not get Spark's persisted DSL
  configuration — the action's accepted inputs are missing, and every write is
  rejected.
  """

  use Ash.Resource,
    domain: AshScylla.TextDomain,
    data_layer: AshScylla.DataLayer

  import AshScylla.DataLayer.Dsl, only: [scylla: 1]

  scylla do
    repo(AshScylla.TestRepo)
    table("text_items")
    keyspace("ash_scylla_text_test")
    consistency(:one)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true, allow_nil?: true)
    attribute(:note, :string, public?: true, allow_nil?: true)
  end

  actions do
    # A create action on a non-embedded resource accepts nothing by default:
    # the attributes have to be listed explicitly.
    create :create do
      accept([:name, :note])
    end

    defaults([:read, :update, :destroy])
  end
end

defmodule AshScylla.TextDomain do
  @moduledoc false

  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshScylla.TextResource)
  end
end
