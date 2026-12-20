defmodule AshScylla.DataLayer.SchemaMigrationBranchesTest do
  @moduledoc """
  Branch-level coverage for `AshScylla.DataLayer.SchemaMigration`: failing
  introspection queries, repo fallbacks during migrate, Xandra result shapes,
  and materialized-view DDL generation.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AshScylla.DataLayer.SchemaMigration

  defmodule ViewResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.TestRepo)
      table("branch_view_items")
      materialized_view({:by_email, primary_key: [:email, :id]})
      materialized_view({:by_status, primary_key: [:status, :id]})
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:email, :string)
      attribute(:status, :string)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule IndexFetchFailingRepo do
    @moduledoc false
    def query(query, _params, _opts) do
      if query =~ "system_schema.indexes" do
        {:error, :index_unavailable}
      else
        {:ok, %{content: [], columns: []}}
      end
    end
  end

  defmodule ViewFetchFailingRepo do
    @moduledoc false
    def query(query, _params, _opts) do
      if query =~ "system_schema.views" do
        {:error, :views_unavailable}
      else
        {:ok, %{content: [], columns: []}}
      end
    end
  end

  describe "diff/2 when introspection queries fail" do
    test "falls back to no live indexes when the index query fails" do
      log =
        capture_log(fn ->
          statements = SchemaMigration.diff(AshScylla.TestResource, IndexFetchFailingRepo)
          assert statements == SchemaMigration.generate(AshScylla.TestResource)
        end)

      assert log =~ "Failed to fetch indexes"
    end

    test "falls back to no live views when the view query fails" do
      log =
        capture_log(fn ->
          statements = SchemaMigration.diff(AshScylla.TestResource, ViewFetchFailingRepo)
          assert statements == SchemaMigration.generate(AshScylla.TestResource)
        end)

      assert log =~ "Failed to fetch materialized views"
    end
  end

  defmodule MigrateFallbackRepo do
    @moduledoc false

    def config, do: [nodes: ["127.0.0.1:1"], keyspace: "fallback_ks", connect_timeout: 100]

    def nodes do
      Process.put(:schema_migration_nodes_resolved, true)
      ["127.0.0.1:1"]
    end

    def keyspace do
      Process.put(:schema_migration_keyspace_resolved, true)
      "fallback_ks"
    end

    def query(_query, _params, _opts) do
      {:error, %{message: "unconfigured table fallback_items"}}
    end
  end

  describe "migrate/3 repo fallbacks" do
    test "resolves nodes and keyspace from the repo when no connection is registered" do
      Process.delete(:schema_migration_nodes_resolved)
      Process.delete(:schema_migration_keyspace_resolved)

      assert {:error, _reason} =
               SchemaMigration.migrate(AshScylla.TestResourceNoKeyspace, MigrateFallbackRepo,
                 connect_timeout: 100
               )

      assert Process.get(:schema_migration_nodes_resolved)
      assert Process.get(:schema_migration_keyspace_resolved)
    end
  end

  defmodule ThreeTupleColumnsRepo do
    @moduledoc false
    def query(_query, _params, _opts) do
      {:ok,
       %{
         content: [["id", "uuid"]],
         columns: [
           {"system_schema", "columns", "column_name"},
           {"system_schema", "columns", "type"}
         ]
       }}
    end
  end

  defmodule StringColumnsRepo do
    @moduledoc false
    def query(_query, _params, _opts) do
      {:ok,
       %{
         content: [["name", "text"]],
         columns: ["column_name", "type"]
       }}
    end
  end

  describe "fetch_table_schema/2 column metadata shapes" do
    test "maps 3-tuple column metadata and truncates rows to the metadata" do
      assert {:ok, schema} =
               SchemaMigration.fetch_table_schema(AshScylla.TestResource, ThreeTupleColumnsRepo)

      assert [column] = schema.columns
      assert column.name == "id"
      assert column.type == "uuid"
      assert column.kind == nil
      assert column.position == nil
    end

    test "maps plain string column metadata" do
      assert {:ok, schema} =
               SchemaMigration.fetch_table_schema(AshScylla.TestResource, StringColumnsRepo)

      assert [column] = schema.columns
      assert column.name == "name"
      assert column.type == "text"
    end
  end

  defmodule MixedIndexRowsRepo do
    @moduledoc false
    def query(_query, _params, _opts) do
      {:ok,
       %{
         content: [
           ["idx_list", "COMPOSITES", "{}"],
           %{"index_name" => "idx_map", "kind" => "KEYS", "options" => "{'a': 'b'}"}
         ],
         columns: [
           {"system_schema", "indexes", "index_name"},
           {"system_schema", "indexes", "kind"},
           {"system_schema", "indexes", "options"}
         ]
       }}
    end
  end

  defmodule StringIndexColumnsRepo do
    @moduledoc false
    def query(_query, _params, _opts) do
      {:ok,
       %{
         content: [["idx_string", "COMPOSITES", "{}"]],
         columns: ["index_name", "kind", "options"]
       }}
    end
  end

  describe "fetch_indexes/2 row normalization" do
    test "zips list rows with 3-tuple columns and passes map rows through" do
      assert {:ok, indexes} =
               SchemaMigration.fetch_indexes(AshScylla.TestResource, MixedIndexRowsRepo)

      assert Enum.map(indexes, & &1.index_name) == ["idx_list", "idx_map"]

      assert Enum.at(indexes, 1) == %{
               index_name: "idx_map",
               kind: "KEYS",
               options: "{'a': 'b'}"
             }
    end

    test "zips list rows with string columns" do
      assert {:ok, [index]} =
               SchemaMigration.fetch_indexes(AshScylla.TestResource, StringIndexColumnsRepo)

      assert index == %{index_name: "idx_string", kind: "COMPOSITES", options: "{}"}
    end
  end

  defmodule ExistingViewRepo do
    @moduledoc false

    def keyspace, do: "branch_ks"

    def query(query, _params, _opts) do
      cond do
        query =~ "system_schema.indexes" ->
          {:ok, %{content: [], columns: []}}

        query =~ "system_schema.views" ->
          {:ok,
           %{
             content: [
               ["by_email", "branch_view_items", "email IS NOT NULL", true, ["id", "email"]]
             ],
             columns: [
               {"system_schema", "views", "view_name"},
               {"system_schema", "views", "base_table_name"},
               {"system_schema", "views", "where_clause"},
               {"system_schema", "views", "include_all_columns"},
               {"system_schema", "views", "columns"}
             ]
           }}

        true ->
          {:ok,
           %{
             content: [["id"], ["email"], ["status"]],
             columns: [{"system_schema", "columns", "column_name"}]
           }}
      end
    end
  end

  describe "materialized view DDL generation" do
    test "diff/2 only creates views that are not in the live schema" do
      statements = SchemaMigration.diff(ViewResource, ExistingViewRepo)

      assert [statement] = statements
      assert statement =~ ~s("by_status")
      refute statement =~ ~s("by_email")
    end

    test "generate/1 renders every configured view" do
      statements = SchemaMigration.generate(ViewResource)
      view_statements = Enum.filter(statements, &(&1 =~ "CREATE MATERIALIZED VIEW"))

      assert length(view_statements) == 2
      assert Enum.any?(view_statements, &(&1 =~ ~s("by_email")))
      assert Enum.any?(view_statements, &(&1 =~ ~s("by_status")))
    end
  end
end
