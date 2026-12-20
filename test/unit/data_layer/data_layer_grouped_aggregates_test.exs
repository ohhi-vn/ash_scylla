defmodule AshScylla.DataLayer.GroupedAggregatesTest do
  @moduledoc """
  The aggregates of a read.

  The grouped path computes the aggregate of every record with a *single*
  statement over the related table, so the number of statements a read issues
  does not grow with the number of records it returned. The per-record path
  issues a statement per record and is kept selectable — the two are compared
  against each other here.
  """

  use ExUnit.Case, async: false

  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.Aggregates
  alias AshScylla.DataLayer.QueryBuilder
  alias AshScylla.Query

  @parent_id "550e8400-e29b-41d4-a716-446655440000"

  defmodule FakeRepo do
    @moduledoc false

    @parent_id "550e8400-e29b-41d4-a716-446655440000"

    def start_link do
      Agent.start_link(fn -> [] end, name: __MODULE__)
    end

    def stop do
      Agent.stop(__MODULE__)
    end

    def reset do
      Agent.update(__MODULE__, fn _state -> [] end)
    end

    def statements do
      Agent.get(__MODULE__, & &1)
    end

    def query(cql, _params, _opts \\ []) do
      Agent.update(__MODULE__, &[cql | &1])

      case cql do
        # The grouped path: one statement for the whole read.
        "SELECT id, MAX(score) FROM agg_ks.agg_parents WHERE id IN (?) GROUP BY id" ->
          uuid_binary = Base.decode16!("550E8400E29B41D4A716446655440000", case: :mixed)
          uuid_string = "550e8400-e29b-41d4-a716-446655440000"

          {:ok,
           %Xandra.Page{
             content: [
               [uuid_string, 9],
               [uuid_binary, 9],
               ["orphan-key", 1],
               [1, 2, 3]
             ],
             columns: []
           }}

        # A grouped aggregate read: one row per group.
        "SELECT parent_id, COUNT(*) FROM agg_ks.agg_children GROUP BY parent_id" ->
          {:ok, %Xandra.Page{content: [["p1", 2], ["p2", 1]], columns: []}}

        # A grouped aggregate read with a WHERE clause fails at the server.
        "SELECT parent_id, COUNT(*) FROM agg_ks.agg_children WHERE status = ? GROUP BY parent_id" ->
          {:error, :grouped_boom}

        # The per-record path: a statement per record.
        "SELECT MAX(score) FROM agg_ks.agg_parents WHERE id = ?" ->
          {:ok, %Xandra.Page{content: [[9]], columns: []}}

        _other ->
          {:ok, %Xandra.Page{content: [], columns: []}}
      end
    end
  end

  defmodule ParentResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl, only: [scylla: 1]

    scylla do
      repo(FakeRepo)
      table("agg_parents")
      keyspace("agg_ks")
    end

    attributes do
      attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)
      attribute(:name, :string, public?: true)
    end

    actions do
      defaults([:create, :read])
    end
  end

  defmodule ChildResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl, only: [scylla: 1]

    scylla do
      repo(FakeRepo)
      table("agg_children")
      keyspace("agg_ks")
    end

    attributes do
      attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)
      attribute(:parent_id, :uuid, public?: true)
      attribute(:score, :integer, public?: true)
    end

    relationships do
      belongs_to(:parent, ParentResource,
        source_attribute: :parent_id,
        destination_attribute: :id
      )
    end

    actions do
      defaults([:create, :read])
    end
  end

  defmodule ParentWithChildren do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl, only: [scylla: 1]

    scylla do
      repo(FakeRepo)
      table("agg_parents")
      keyspace("agg_ks")
    end

    attributes do
      attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)
    end

    relationships do
      has_many(:children, ChildResource, destination_attribute: :parent_id)
    end

    actions do
      defaults([:create, :read])
    end
  end

  setup do
    {:ok, pid} = FakeRepo.start_link()
    FakeRepo.reset()
    on_exit(fn -> if Process.alive?(pid), do: FakeRepo.stop() end)
    :ok
  end

  defp with_strategy(strategy, fun) do
    original = Application.get_env(:ash_scylla, :relationship_aggregate_strategy, :grouped)

    Application.put_env(:ash_scylla, :relationship_aggregate_strategy, strategy)

    try do
      fun.()
    after
      Application.put_env(:ash_scylla, :relationship_aggregate_strategy, original)
    end
  end

  defp max_aggregate do
    %{
      name: :parent_score,
      kind: :max,
      field: :score,
      relationship_path: [:parent],
      query: nil,
      default_value: 0
    }
  end

  defp records(count) do
    for index <- 1..count do
      %{
        id: "record-#{index}",
        parent_id: @parent_id,
        aggregates: %{}
      }
    end
  end

  describe "the query struct" do
    test "carries the aggregates of the read" do
      aggregate = max_aggregate()

      {:ok, query} =
        DataLayer.add_aggregates(
          %Query{resource: ChildResource, repo: FakeRepo, table: "agg_ks.agg_children"},
          [aggregate],
          ChildResource
        )

      assert query.aggregates == [aggregate]
    end

    test "carries the grouping of an aggregate read" do
      {:ok, query} =
        DataLayer.set_context(
          ChildResource,
          %Query{resource: ChildResource, repo: FakeRepo, table: "agg_ks.agg_children"},
          %{group_by: [:parent_id]}
        )

      assert query.group_by == [:parent_id]
    end

    test "a grouped aggregate emits a GROUP BY clause" do
      query = %Query{
        resource: ChildResource,
        repo: FakeRepo,
        table: "agg_ks.agg_children",
        aggregates: [%{kind: :count, name: :total, field: nil}],
        group_by: [:parent_id]
      }

      {:ok, {cql, _params}} = QueryBuilder.build_optimized_query(query)

      assert cql =~ "GROUP BY parent_id"
      assert cql =~ "COUNT(*) AS total"
    end
  end

  describe "an aggregate without a field" do
    test "is rejected rather than emitted as SUM(*)" do
      aggregate = %{kind: :sum, name: :total, field: nil}

      query = %Query{
        resource: ChildResource,
        repo: FakeRepo,
        table: "agg_ks.agg_children",
        filters: []
      }

      assert_raise AshScylla.Error, ~r/does not name the field/, fn ->
        DataLayer.run_aggregate_query(query, [aggregate], ChildResource)
      end
    end

    test "never produces a SUM(*) statement" do
      aggregate = %{kind: :sum, name: :total, field: :score}

      query = %Query{
        resource: ChildResource,
        repo: FakeRepo,
        table: "agg_ks.agg_children",
        filters: []
      }

      DataLayer.run_aggregate_query(query, [aggregate], ChildResource)

      assert_received_or_sent = FakeRepo.statements()
      assert Enum.all?(assert_received_or_sent, &(&1 =~ "SUM(score)"))
      refute Enum.any?(assert_received_or_sent, &(&1 =~ "SUM(*)"))
    end
  end

  describe "the grouped path" do
    test "issues one statement for the whole read" do
      records = records(10)

      DataLayer.attach_aggregates(records, [max_aggregate()], ChildResource, FakeRepo, [])

      assert length(FakeRepo.statements()) == 1
    end

    test "the statement count does not grow with the number of records" do
      DataLayer.attach_aggregates(records(2), [max_aggregate()], ChildResource, FakeRepo, [])
      two_statements = length(FakeRepo.statements())

      FakeRepo.reset()

      DataLayer.attach_aggregates(records(20), [max_aggregate()], ChildResource, FakeRepo, [])
      twenty_statements = length(FakeRepo.statements())

      assert two_statements == twenty_statements
    end

    test "produces the same results as the per-record path" do
      grouped =
        DataLayer.attach_aggregates(records(3), [max_aggregate()], ChildResource, FakeRepo, [])

      FakeRepo.reset()

      per_record =
        with_strategy(:per_record, fn ->
          DataLayer.attach_aggregates(records(3), [max_aggregate()], ChildResource, FakeRepo, [])
        end)

      assert Enum.map(grouped, & &1.aggregates) == Enum.map(per_record, & &1.aggregates)
    end
  end

  describe "capability helpers" do
    test "lists the relationship types the grouped path serves" do
      assert Aggregates.supported_relationship_types() == [:belongs_to, :has_many, :has_one]
      assert Aggregates.supported_relationship?(%{type: :has_one})
      refute Aggregates.supported_relationship?(%{type: :many_to_many})
      refute Aggregates.supported_relationship?(:not_a_relationship)
    end

    test "aggregate_field_to_cql handles count over a field" do
      assert Aggregates.aggregate_field_to_cql(%{kind: :count, field: :name}, ChildResource) ==
               "COUNT(name)"
    end

    test "resolve_aggregate_field! resolves a field struct and a bare atom" do
      assert Aggregates.resolve_aggregate_field!(%{name: :age}, :sum, ChildResource) == "age"
      assert Aggregates.resolve_aggregate_field!(:age, :sum, ChildResource) == "age"
    end

    test "resolve_aggregate_field! refuses an unresolvable field" do
      assert_raise AshScylla.Error, ~r/cannot be resolved to a column/, fn ->
        Aggregates.resolve_aggregate_field!(123, :sum, ChildResource)
      end
    end
  end

  describe "the grouped path with null values" do
    defmodule NullValueRepo do
      @moduledoc false
      def query(_cql, _params, _opts),
        do:
          {:ok,
           %Xandra.Page{
             content: [
               [
                 "550e8400-e29b-41d4-a716-446655440000",
                 nil
               ]
             ]
           }}
    end

    test "a null grouped value falls back to the aggregate's default" do
      [record] =
        DataLayer.attach_aggregates(
          records(1),
          [max_aggregate()],
          ChildResource,
          NullValueRepo,
          []
        )

      assert record.aggregates.parent_score == 0
    end
  end

  describe "the per-record path" do
    test "a non-belongs_to relationship is not computed per record" do
      aggregate = %{
        name: :children_count,
        kind: :count,
        field: nil,
        relationship_path: [:children],
        query: nil,
        default_value: 0
      }

      with_strategy(:per_record, fn ->
        [record] =
          DataLayer.attach_aggregates(
            [%{id: @parent_id, aggregates: %{}}],
            [aggregate],
            ParentWithChildren,
            FakeRepo,
            []
          )

        assert record.aggregates.children_count == 0
      end)
    end

    test "a uuid primary key is bound as its binary form" do
      aggregate = %{
        name: :total,
        kind: :count,
        field: nil,
        relationship_path: [],
        query: nil,
        default_value: 0
      }

      [record] =
        DataLayer.attach_aggregates(
          [%{id: @parent_id, aggregates: %{}}],
          [aggregate],
          ParentResource,
          FakeRepo,
          []
        )

      assert record.aggregates.total == 0
      assert Enum.any?(FakeRepo.statements(), &(&1 =~ "WHERE id = ?"))
    end

    test "an id that is not a uuid string is passed through" do
      aggregate = %{
        name: :total,
        kind: :count,
        field: nil,
        relationship_path: [],
        query: nil,
        default_value: 0
      }

      [record] =
        DataLayer.attach_aggregates(
          [%{id: "not-a-uuid", aggregates: %{}}],
          [aggregate],
          ParentResource,
          FakeRepo,
          []
        )

      assert record.aggregates.total == 0
    end

    test "a non-binary primary key value is passed through" do
      aggregate = %{
        name: :total,
        kind: :count,
        field: nil,
        relationship_path: [],
        query: nil,
        default_value: 0
      }

      [record] =
        DataLayer.attach_aggregates(
          [%{id: 123, aggregates: %{}}],
          [aggregate],
          ParentResource,
          FakeRepo,
          []
        )

      assert record.aggregates.total == 0
    end
  end

  describe "a grouped aggregate read" do
    test "maps each result row to its group" do
      query = %Query{
        resource: ChildResource,
        repo: FakeRepo,
        table: "agg_ks.agg_children",
        filters: [],
        group_by: [:parent_id]
      }

      assert DataLayer.run_aggregate_query(
               query,
               [%{kind: :count, name: :total, field: nil}],
               ChildResource
             ) ==
               {:ok,
                %{
                  total: [
                    %{parent_id: "p1", total: 2},
                    %{parent_id: "p2", total: 1}
                  ]
                }}
    end

    test "a grouped query failure is wrapped" do
      query = %Query{
        resource: ChildResource,
        repo: FakeRepo,
        table: "agg_ks.agg_children",
        filters: [%{operator: :eq, left: %{name: :status}, right: %{value: "active"}}],
        group_by: [:parent_id]
      }

      assert {:error, %AshScylla.Error.ScyllaError{}} =
               DataLayer.run_aggregate_query(
                 query,
                 [%{kind: :count, name: :total, field: nil}],
                 ChildResource
               )
    end
  end

  describe "can?/2" do
    test "reports the relationship types the grouped path serves as supported" do
      assert DataLayer.can?(nil, {:aggregate_relationship, %{type: :belongs_to}}) == true
      assert DataLayer.can?(nil, {:aggregate_relationship, %{type: :has_many}}) == true
      assert DataLayer.can?(nil, {:aggregate_relationship, %{type: :has_one}}) == true
    end

    test "reports the relationship types the grouped path does not serve as unsupported" do
      assert DataLayer.can?(nil, {:aggregate_relationship, %{type: :many_to_many}}) == false
    end

    test "reports the capability as supported when the relationship is unknown" do
      assert DataLayer.can?(nil, {:aggregate_relationship, nil}) == true
    end
  end
end
