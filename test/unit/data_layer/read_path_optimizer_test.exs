defmodule AshScylla.ReadPathOptimizerTest do
  @moduledoc """
  Verifies that the read path's execution options are produced by
  `AshScylla.DataLayer.QueryOptimizer`.

  The optimizer is the library's single place for deciding how a query is
  executed: it sizes the page according to the shape of the query, and it
  carries the speculative-retry and serial-consistency settings. When the
  read path built its own option list instead, none of that applied.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.QueryOptimizer

  defmodule OptimizerRepo do
    @moduledoc false

    # Mirrors what `AshScylla.Repo` generates: the configuration is read from
    # the application environment.
    def config, do: Application.get_env(:ash_scylla, __MODULE__) || []

    def query(_query, _params, opts \\ []) do
      send(self(), {:ash_scylla_query, opts})
      {:ok, %Xandra.Page{content: [], columns: []}}
    end
  end

  defmodule OptimizerResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(OptimizerRepo)
      table("optimizer_items")
      keyspace("optimizer_ks")
      consistency(:one)
      secondary_index(:name)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
      attribute(:age, :integer, public?: true)
    end

    actions do
      defaults([:create, :read, :update, :destroy])
    end
  end

  defp base_query(filters \\ []) do
    %AshScylla.Query{
      resource: OptimizerResource,
      repo: OptimizerRepo,
      table: "optimizer_ks.optimizer_items",
      filters: filters,
      sorts: [],
      limit: nil,
      select: nil,
      tenant: nil,
      context: %{}
    }
  end

  describe "the read path's execution options" do
    test "are produced by the optimizer" do
      DataLayer.run_query(base_query(), OptimizerResource)

      assert_received {:ash_scylla_query, opts}

      # Everything the optimizer produces is present.
      assert opts[:consistency] == :one
      assert opts[:timeout] == 30_000
      assert opts[:keyspace] == "optimizer_ks"

      # ... and the page size is the one the optimizer computed for this query.
      assert opts[:page_size] == QueryOptimizer.optimal_page_size(base_query())
    end

    test "use a small page for a point lookup" do
      filters = [%{left: %{name: :id}, operator: :eq, right: %{value: "abc"}}]
      query = base_query(filters)

      DataLayer.run_query(query, OptimizerResource)

      assert_received {:ash_scylla_query, opts}
      assert opts[:page_size] == QueryOptimizer.optimal_page_size(query)
      assert opts[:page_size] < 100
    end

    test "use a large page for a full scan" do
      query = base_query()

      DataLayer.run_query(query, OptimizerResource)

      assert_received {:ash_scylla_query, opts}
      assert opts[:page_size] == QueryOptimizer.optimal_page_size(query)
      assert opts[:page_size] >= 100
    end

    test "carry the speculative retry and serial consistency the repository configures" do
      original = Application.get_env(:ash_scylla, OptimizerRepo)

      Application.put_env(:ash_scylla, OptimizerRepo,
        nodes: ["127.0.0.1:9042"],
        keyspace: "optimizer_ks",
        speculative_retry: :custom,
        speculative_retry_delay_ms: 500,
        serial_consistency: :serial
      )

      on_exit(fn ->
        if original,
          do: Application.put_env(:ash_scylla, OptimizerRepo, original),
          else: Application.delete_env(:ash_scylla, OptimizerRepo)
      end)

      DataLayer.run_query(base_query(), OptimizerResource)

      assert_received {:ash_scylla_query, opts}
      assert opts[:speculative_retry] == :custom
      assert opts[:speculative_retry_delay_ms] == 500
      assert opts[:serial_consistency] == :serial
    end
  end
end
