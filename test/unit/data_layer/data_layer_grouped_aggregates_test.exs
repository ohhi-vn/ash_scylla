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
  alias AshScylla.DataLayer.QueryBuilder
  alias AshScylla.Query

  @parent_id "550e8400-e29b-41d4-a716-446655440000"
  @other_parent_id "550e8400-e29b-41d4-a716-446655440001"

  defmodule FakeRepo do
    @moduledoc false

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

    def query(cql, params, _opts \\ []) do
      Agent.update(__MODULE__, &[cql | &1])

      case cql do
        # The grouped path: one statement for the whole read.
        "SELECT parent_id, MAX(score) FROM agg_ks.agg_children " <>
            "WHERE parent_id IN (?) GROUP BY parent_id" ->
          {:ok, %Xandra.Page{content: [[@parent_id, 9]], columns: []}}

        # The per-record path: a statement per record.
        "SELECT MAX(score) FROM agg_ks.agg_children WHERE id = ?" ->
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

  @other_parent_id "550e8400-e29b-41d4-a716-446655440001"
end
