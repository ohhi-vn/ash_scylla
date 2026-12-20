# Copyright [2024] AshScylla Contributors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule AshScylla.DataLayer.SchemaMigration do
  @moduledoc """
  Automatic schema migration support for AshScylla.

  Compares Ash resource definitions against the live ScyllaDB schema
  and generates the necessary DDL statements to bring the schema in sync.

  Since CQL has no transactional DDL, each statement is executed independently.

  ## Usage

      # Generate migration DDL for a resource
      statements = AshScylla.DataLayer.SchemaMigration.generate(MyApp.User)

      # Execute the migration
      AshScylla.Migrator.run(nodes, statements)

      # Or use the convenience function
      AshScylla.DataLayer.SchemaMigration.migrate(MyApp.User, repo)

      # Check what would change without executing
      AshScylla.DataLayer.SchemaMigration.plan(MyApp.User, repo)

  ## Migration Flow

  1. Fetch live table/index/view schema from `system_schema`
  2. Compare against Ash resource attributes and DSL config
  3. Generate `CREATE TABLE IF NOT EXISTS`, `ALTER TABLE ADD`,
     `CREATE INDEX IF NOT EXISTS`, `CREATE MATERIALIZED VIEW IF NOT EXISTS`
  4. Execute via `AshScylla.Migrator.run!/3`
  """

  require Logger

  alias Ash.Resource.Info
  alias AshScylla.DataLayer.Dsl
  alias AshScylla.DataLayer.MaterializedView
  alias AshScylla.DataLayer.SchemaUtils
  alias AshScylla.Identifier
  alias AshScylla.Migration
  alias AshScylla.Migrator

  @doc """
  Generates all DDL statements needed to bring a resource's schema in sync.

  Returns a list of CQL statement strings. This includes:
  - CREATE TABLE IF NOT EXISTS
  - ALTER TABLE ADD for new columns
  - CREATE INDEX IF NOT EXISTS for new secondary indexes
  - CREATE MATERIALIZED VIEW IF NOT EXISTS for new views
  - CREATE TYPE IF NOT EXISTS for UDTs
  """
  @spec generate(module()) :: [String.t()]
  def generate(resource) do
    table_cql = [Migration.create_table_cql(resource)]
    index_cql = Migration.create_secondary_indexes_cql(resource)
    view_cql = generate_views(resource)

    table_cql ++ index_cql ++ view_cql
  end

  @doc """
  Generates DDL statements by comparing resource against live schema.

  Only returns statements for actual changes needed.
  """
  @spec diff(module(), module()) :: [String.t()]
  def diff(resource, repo) do
    case fetch_table_schema(resource, repo) do
      {:ok, live_schema} ->
        live_indexes = safe_fetch_indexes(resource, repo)
        live_views = safe_fetch_materialized_views(resource, repo)

        attributes = Info.attributes(resource)
        live_columns = Map.get(live_schema, :columns, [])

        column_diff = diff_columns(attributes, live_columns)

        add_column_cql =
          if column_diff.add != [] do
            generate_add_columns(resource, column_diff.add)
          else
            []
          end

        new_index_cql = generate_new_indexes(resource, live_indexes)
        new_view_cql = generate_new_views(resource, live_views)

        # If table doesn't exist yet, generate full DDL
        if live_columns == [] do
          generate(resource)
        else
          add_column_cql ++ new_index_cql ++ new_view_cql
        end

      {:error, reason} ->
        # If the table doesn't exist (unconfigured table), generate full DDL
        # instead of silently returning nothing.
        if table_not_found_error?(reason) do
          Logger.warning(
            "Table doesn't exist for #{inspect(resource)}, generating full schema DDL"
          )

          generate(resource)
        else
          Logger.error("Failed to diff schema for #{inspect(resource)}: #{inspect(reason)}")
          []
        end
    end
  end

  # Resolves the keyspace to diff against. Prefers the keyspace declared on
  # the resource via DSL (e.g. `scylla do keyspace(...)`) so that migration
  # statements are generated and diffed against the correct keyspace even when
  # it differs from the repo's configured keyspace. Falls back to the repo
  # keyspace when the resource doesn't declare one.
  defp migration_keyspace(resource, repo) do
    case AshScylla.Migration.keyspace(resource) do
      nil -> repo.keyspace()
      ks -> ks
    end
  end

  # Resolves the keyspace a resource's statements are *executed* against.
  #
  # A resource that declares its own keyspace is migrated into that keyspace —
  # the declaration is the most specific statement of intent, and it is what
  # keeps several domains of one application apart.
  #
  # A resource that does not declare one is migrated into the keyspace the run
  # is using: an explicit override (e.g. `mix ash_scylla.migrate --keyspace`)
  # when one was given, otherwise the running connection's keyspace, and the
  # repository's keyspace as a last resort.
  defp execution_keyspace(resource, repo, opts) do
    case AshScylla.Migration.keyspace(resource) do
      nil -> Keyword.get(opts, :keyspace) || resolve_keyspace(repo)
      ks -> ks
    end
  end

  @doc false
  @spec table_not_found_error?(term()) :: boolean()
  def table_not_found_error?(%{message: msg}) when is_binary(msg),
    do: String.contains?(msg, "unconfigured table")

  def table_not_found_error?(_), do: false

  defp safe_fetch_indexes(resource, repo) do
    case fetch_indexes(resource, repo) do
      {:ok, indexes} ->
        indexes

      {:error, reason} ->
        Logger.warning("Failed to fetch indexes for #{inspect(resource)}: #{inspect(reason)}")
        []
    end
  end

  defp safe_fetch_materialized_views(resource, repo) do
    case fetch_materialized_views(resource, repo) do
      {:ok, views} ->
        views

      {:error, reason} ->
        Logger.warning(
          "Failed to fetch materialized views for #{inspect(resource)}: #{inspect(reason)}"
        )

        []
    end
  end

  @doc """
  Executes all migration DDL for a resource against a repo.

  Options:
  - `:nodes` - Override nodes (defaults to repo nodes)
  - `:keyspace` - Override keyspace (defaults to repo keyspace)
  - `:dry_run` - If true, only log statements without executing
  """
  @spec migrate(module(), module(), keyword()) ::
          {:ok, [term()]} | {:error, {non_neg_integer(), term()}}
  def migrate(resource, repo, opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, false)
    statements = diff(resource, repo)

    if statements == [] do
      Logger.info("No schema changes needed for #{inspect(resource)}")
      {:ok, []}
    else
      if dry_run do
        Logger.info("Dry run - would execute the following statements:")
        Enum.each(statements, &Logger.info/1)
        {:ok, statements}
      else
        nodes = Keyword.get(opts, :nodes, resolve_nodes(repo))

        # The statements must be executed against the *resource's* keyspace,
        # not the repository's. An application with several domains (or a
        # resource that declares its own keyspace) would otherwise diff
        # against the right keyspace but create or alter the table in the
        # wrong one.
        migration_opts =
          opts
          |> Keyword.put_new(:keyspace, execution_keyspace(resource, repo, opts))
          |> Keyword.put_new(:nodes, nodes)

        Migrator.run(nodes, statements, migration_opts)
      end
    end
  end

  defp resolve_nodes(repo) do
    case AshScylla.Connection.get_conn(repo) do
      %AshScylla.Connection{nodes: nodes} when nodes != [] -> nodes
      _ -> repo.nodes()
    end
  end

  defp resolve_keyspace(repo) do
    case AshScylla.Connection.get_conn(repo) do
      %AshScylla.Connection{keyspace: ks} when is_binary(ks) -> ks
      _ -> repo.keyspace()
    end
  end

  @doc """
  Returns a list of DDL statements that would be executed without running them.
  """
  @spec plan(module(), module()) :: {:ok, [String.t()]}
  def plan(resource, repo) do
    statements = diff(resource, repo)
    {:ok, statements}
  end

  @doc """
  Fetches the current table schema from ScyllaDB.

  Returns a map with column definitions.
  """
  @spec fetch_table_schema(module(), module()) ::
          {:ok, %{columns: [any()], keyspace: term(), table: String.t()}} | {:error, term()}
  def fetch_table_schema(resource, repo) do
    keyspace = migration_keyspace(resource, repo)
    table_name = SchemaUtils.get_table_name(resource)

    query = """
    SELECT * FROM system_schema.columns
    WHERE keyspace_name = ? AND table_name = ?
    """

    case repo.query(query, [keyspace, table_name], consistency: :quorum) do
      {:ok, result} ->
        columns =
          result
          |> Map.get(:content, [])
          |> Enum.map(&column_from_row(result, &1))

        {:ok, %{columns: columns, keyspace: keyspace, table: table_name}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Xandra returns rows as lists; map them to column-name-keyed maps
  # using the result's column metadata.
  defp column_from_row(result, row) do
    row_map = row_to_column_map(result, row)

    %{
      name: row_map["column_name"],
      type: row_map["type"],
      kind: row_map["kind"],
      position: row_map["position"],
      clustering_order: row_map["clustering_order"]
    }
  end

  defp row_to_column_map(result, row) do
    case Map.get(result, :columns) do
      nil ->
        row

      cols when is_list(cols) ->
        zip_row_columns(cols, row)
    end
  end

  defp zip_row_columns(cols, row) do
    cols
    |> Enum.map(fn
      {_ks, _tbl, name, _type} -> name
      {_ks, _tbl, name} -> name
      name when is_binary(name) -> name
    end)
    |> Enum.zip(row)
    |> Map.new()
  end

  @doc """
  Fetches existing indexes for a table.
  """
  @spec fetch_indexes(module(), module()) :: {:ok, [map()]} | {:error, term()}
  def fetch_indexes(resource, repo) do
    table_name = SchemaUtils.get_table_name(resource)
    keyspace = migration_keyspace(resource, repo)

    query = """
    SELECT * FROM system_schema.indexes
    WHERE keyspace_name = ? AND table_name = ?
    """

    case repo.query(query, [keyspace, table_name], consistency: :quorum) do
      {:ok, result} ->
        indexes =
          result
          |> result_rows()
          |> Enum.map(fn row ->
            %{
              index_name: row["index_name"],
              kind: row["kind"],
              options: row["options"]
            }
          end)

        {:ok, indexes}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Fetches existing materialized views for a table.

  Note: system_schema.views does not support filtering by base_table_name
  (it's not part of the primary key), so we query all views for the keyspace
  and filter in Elixir to avoid the "ALLOW FILTERING" error.
  """
  @spec fetch_materialized_views(module(), module()) :: {:ok, [map()]} | {:error, term()}
  def fetch_materialized_views(resource, repo) do
    keyspace = migration_keyspace(resource, repo)
    table_name = SchemaUtils.get_table_name(resource)

    query = """
    SELECT * FROM system_schema.views
    WHERE keyspace_name = ?
    """

    case repo.query(query, [keyspace], consistency: :quorum) do
      {:ok, result} ->
        views =
          result
          |> result_rows()
          |> Enum.filter(fn row -> row["base_table_name"] == table_name end)
          |> Enum.map(fn row ->
            %{
              view_name: row["view_name"],
              base_table_name: row["base_table_name"],
              where_clause: row["where_clause"],
              include_all_columns: row["include_all_columns"],
              columns: row["columns"]
            }
          end)

        {:ok, views}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Normalizes a Xandra query result into a list of string-keyed maps.
  # Rows may already be maps, or positional lists that must be zipped with the
  # column names. Xandra columns can be 4-tuples ({keyspace, table, name, type}),
  # 3-tuples ({keyspace, table, name}) or plain strings (some test fakes).
  @spec result_rows(term()) :: [map()]
  defp result_rows(result) do
    cols = Map.get(result, :columns) || []

    col_names =
      if cols == [] do
        []
      else
        Enum.map(cols, fn
          {_ks, _tbl, name, _type} -> name
          {_ks, _tbl, name} -> name
          name when is_binary(name) -> name
        end)
      end

    result
    |> Map.get(:content, [])
    |> Enum.map(fn
      row when is_map(row) -> row
      row when is_list(row) -> Enum.zip(col_names, row) |> Map.new()
    end)
  end

  @doc """
  Compares resource attributes against live columns and returns
  lists of columns to add, type-change, etc.
  """
  @spec diff_columns([Ash.Resource.Attribute.t()], [map()]) :: %{
          add: [atom()],
          remove: [atom()],
          change_type: [atom()]
        }
  def diff_columns(attributes, live_columns) do
    resource_column_names =
      attributes
      |> Enum.map(fn attr -> to_string(attr.name) end)
      |> MapSet.new()

    live_column_names =
      live_columns
      |> Enum.map(fn col -> col.name end)
      |> MapSet.new()

    add =
      resource_column_names
      |> MapSet.difference(live_column_names)
      |> MapSet.to_list()
      |> Enum.map(&String.to_atom/1)

    remove =
      live_column_names
      |> MapSet.difference(resource_column_names)
      |> MapSet.to_list()
      |> Enum.map(&String.to_atom/1)

    # ScyllaDB does not support ALTER COLUMN TYPE, so we just note them
    change_type = []

    %{add: add, remove: remove, change_type: change_type}
  end

  @doc """
  Generates ALTER TABLE ADD statements for new columns.
  """
  @spec generate_add_columns(module(), [atom()]) :: [String.t()]
  def generate_add_columns(resource, columns) do
    table_name = SchemaUtils.get_table_name(resource)
    keyspace = Migration.keyspace(resource)

    # Qualify the table with the configured keyspace when present so generated
    # DDL is unambiguous even when the connection's `USE keyspace` context is
    # lost (e.g. across separate migration statements). Falls back to an
    # unqualified table name when no keyspace is configured.
    qualified_table_name =
      case keyspace do
        nil ->
          Identifier.quote_name(table_name)

        ks ->
          "#{Identifier.quote_name(ks)}.#{Identifier.quote_name(table_name)}"
      end

    attributes =
      resource
      |> Info.attributes()
      |> Enum.reduce(%{}, fn attr, acc ->
        Map.put(acc, attr.name, attr)
      end)

    columns
    |> Enum.map(fn col_name ->
      case Map.get(attributes, col_name) do
        nil ->
          Logger.warning("Column #{col_name} not found in resource attributes")
          nil

        attr ->
          type_str = attr.type |> Migration.ash_type_to_cql_type(attr.constraints)

          "ALTER TABLE #{qualified_table_name} ADD #{Identifier.quote_name(col_name)} #{type_str}"
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Generates CREATE INDEX statements for new secondary indexes.
  """
  @spec generate_new_indexes(module(), [map()]) :: [String.t()]
  def generate_new_indexes(resource, live_indexes) do
    table_name = SchemaUtils.get_table_name(resource)
    resource_indexes = Dsl.secondary_indexes(resource)
    unindexable = SchemaUtils.unindexable_columns(resource)

    existing_index_names =
      live_indexes
      |> Enum.map(fn idx -> idx.index_name end)
      |> MapSet.new()

    new_indexes =
      Enum.filter(resource_indexes, fn idx ->
        idx.columns
        |> Enum.reject(fn col -> col in unindexable end)
        |> Enum.all?(fn col ->
          index_name = index_name(idx, table_name, col)
          not MapSet.member?(existing_index_names, index_name)
        end)
      end)

    Migration.secondary_index_statements(table_name, new_indexes, unindexable)
  end

  defp index_name(idx, table_name, col) do
    if idx.name, do: "#{idx.name}_#{col}", else: "idx_#{table_name}_#{col}"
  end

  @spec generate_new_views(module(), [map()]) :: [String.t()]
  defp generate_new_views(resource, live_views) do
    table_name = SchemaUtils.get_table_name(resource)
    resource_views = Dsl.materialized_views(resource)

    existing_view_names =
      live_views
      |> Enum.map(fn view -> view.view_name end)
      |> MapSet.new()

    resource_views
    |> Enum.filter(fn view_config ->
      view_name = view_config[:name]
      not MapSet.member?(existing_view_names, to_string(view_name))
    end)
    |> Enum.map(fn view_config ->
      view_name = view_config[:name]
      MaterializedView.create_view_cql(view_name, table_name, view_config[:config] || [])
    end)
  end

  # Uses AshScylla.DataLayer.SchemaUtils for shared functions:
  #   - get_table_name/1
  #   - quote_name/1 (via AshScylla.Identifier.quote_name/1)
  #   - unindexable_columns/1

  @spec generate_views(module()) :: [String.t()]
  defp generate_views(resource) do
    table_name = SchemaUtils.get_table_name(resource)
    views = Dsl.materialized_views(resource)

    views
    |> Enum.map(fn view_config ->
      view_name = view_config[:name]
      MaterializedView.create_view_cql(view_name, table_name, view_config[:config] || [])
    end)
  end
end
