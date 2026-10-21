defmodule AshScylla.DataLayer.DslTruthfulnessTest do
  @moduledoc """
  The `scylla` declaration block is a truthful declaration surface: every
  option it accepts either affects the behaviour of the resource, or is
  refused when the resource is compiled.
  """

  use ExUnit.Case, async: false

  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.Dsl
  alias AshScylla.Migration

  defmodule FakeRepo do
    @moduledoc false

    def query(query, params, opts \\ []) do
      send(self(), {:ash_scylla_query, query, params, opts})

      {:ok, %Xandra.Page{content: [[1]], columns: []}}
    end
  end

  defmodule Resource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl, only: [scylla: 1]

    scylla do
      repo(FakeRepo)
      table("truthful_items")
      keyspace("truthful_ks")
      consistency(:one)
      per_action_consistency(read: :quorum, create: :local_quorum)
      secondary_index(:email, name: "idx_truthful_email")
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:email, :string, public?: true)
      attribute(:name, :string, public?: true)
    end

    actions do
      defaults([:create, :read, :update, :destroy])
    end
  end

  describe "the secondary index options" do
    test "are rendered into the generated index statement" do
      statements =
        Migration.secondary_index_statements(
          "truthful_items",
          [
            %{
              columns: [:email],
              name: "idx_truthful_email",
              options: [name: "idx_truthful_email"]
            }
          ],
          []
        )

      assert [statement] = statements
      assert statement =~ "CREATE INDEX IF NOT EXISTS idx_truthful_email_email"
      assert statement =~ "ON \"truthful_items\" (\"email\")"
    end

    test "are rendered into a custom index statement when the index carries them" do
      statements =
        Migration.secondary_index_statements(
          "truthful_items",
          [
            %{
              columns: [:email],
              name: nil,
              options: [custom: "sai", target: "sstable_size"]
            }
          ],
          []
        )

      assert [statement] = statements
      assert statement =~ "CREATE CUSTOM INDEX IF NOT EXISTS idx_truthful_items_email"
      assert statement =~ "USING 'sai'"
      assert statement =~ "WITH OPTIONS = {'target': 'sstable_size'}"
    end

    test "an index without options is a plain secondary index" do
      statements =
        Migration.secondary_index_statements(
          "truthful_items",
          [%{columns: [:email], name: nil, options: []}],
          []
        )

      assert [statement] = statements
      assert statement =~ "CREATE INDEX IF NOT EXISTS"
      refute statement =~ "WITH OPTIONS"
    end
  end

  describe "the consistency declared per action" do
    test "a read uses the level declared for the read action" do
      query = %AshScylla.Query{
        resource: Resource,
        repo: FakeRepo,
        table: "truthful_ks.truthful_items",
        context: %{action: %{type: :read}}
      }

      opts = DataLayer.build_query_opts_public(Resource, query)

      assert opts[:consistency] == :quorum
    end

    test "a write uses the level declared for the write action" do
      changeset = %Ash.Changeset{
        resource: Resource,
        attributes: %{id: "id", name: "n"},
        action_type: :create,
        tenant: nil
      }

      assert {:ok, _record} = DataLayer.create(Resource, changeset)

      assert_received {:ash_scylla_query, _query, _params, opts}
      assert opts[:consistency] == :local_quorum
    end

    test "the resource's own level is used for an action that declares none" do
      query = %AshScylla.Query{
        resource: Resource,
        repo: FakeRepo,
        table: "truthful_ks.truthful_items",
        context: %{action: %{type: :destroy}}
      }

      opts = DataLayer.build_query_opts_public(Resource, query)

      assert opts[:consistency] == :one
    end
  end

  describe "the pagination mode" do
    defmodule OffsetResource do
      @moduledoc false

      use Ash.Resource,
        domain: nil,
        data_layer: AshScylla.DataLayer

      import AshScylla.DataLayer.Dsl, only: [scylla: 1]

      scylla do
        repo(FakeRepo)
        table("offset_items")
        keyspace("truthful_ks")
        pagination(:offset)
      end

      attributes do
        uuid_primary_key(:id)
      end

      actions do
        defaults([:create, :read])
      end
    end

    test "a resource that declares it is read" do
      assert Dsl.pagination(OffsetResource) == :offset
    end

    test "a paginated read of it is refused with an explicit error" do
      query = %AshScylla.Query{
        resource: OffsetResource,
        repo: FakeRepo,
        table: "truthful_ks.offset_items",
        keyset: %{cursor: nil, direction: :after},
        filters: []
      }

      assert {:error, %AshScylla.Error{} = error} =
               DataLayer.run_query(query, OffsetResource)

      assert Exception.message(error) =~ ":offset"
    end
  end

  describe "the compile-time validation" do
    test "an unknown option is refused with a message naming it" do
      code = """
      defmodule UnknownOptionResource do
        use Ash.Resource, domain: nil, data_layer: AshScylla.DataLayer
        import AshScylla.DataLayer.Dsl, only: [scylla: 1]

        scylla do
          repo(AshScylla.DataLayer.DslTruthfulnessTest.FakeRepo)
          table("unknown_items")
          nonsense(:value)
        end

        attributes do
          uuid_primary_key(:id)
        end
      end
      """

      error = assert_raise ArgumentError, fn -> Code.compile_string(code) end
      assert Exception.message(error) =~ "nonsense"
    end

    test "an invalid consistency level is refused with a message naming it" do
      code = """
      defmodule InvalidConsistencyResource do
        use Ash.Resource, domain: nil, data_layer: AshScylla.DataLayer
        import AshScylla.DataLayer.Dsl, only: [scylla: 1]

        scylla do
          repo(AshScylla.DataLayer.DslTruthfulnessTest.FakeRepo)
          table("invalid_items")
          consistency(:not_a_level)
        end

        attributes do
          uuid_primary_key(:id)
        end
      end
      """

      error = assert_raise ArgumentError, fn -> Code.compile_string(code) end
      assert Exception.message(error) =~ "consistency"
    end

    test "an invalid pagination mode is refused with a message naming it" do
      code = """
      defmodule InvalidPaginationResource do
        use Ash.Resource, domain: nil, data_layer: AshScylla.DataLayer
        import AshScylla.DataLayer.Dsl, only: [scylla: 1]

        scylla do
          repo(AshScylla.DataLayer.DslTruthfulnessTest.FakeRepo)
          table("invalid_pagination_items")
          pagination(:nonsense)
        end

        attributes do
          uuid_primary_key(:id)
        end
      end
      """

      error = assert_raise ArgumentError, fn -> Code.compile_string(code) end
      assert Exception.message(error) =~ "pagination"
    end
  end
end
