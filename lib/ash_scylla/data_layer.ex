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

defmodule AshScylla.DataLayer do
  @moduledoc """
  An Ash data layer for ScyllaDB using Xandra (direct CQL driver).

  This data layer implements the `Ash.DataLayer` behaviour to allow Ash resources
  to be backed by ScyllaDB/Cassandra.

  ## Configuration

  Configure your resource to use this data layer:

      defmodule MyApp.MyResource do
        use Ash.Resource,
          data_layer: AshScylla.DataLayer

        attributes do
          uuid_primary_key :id
          attribute :name, :string
        end

        relationships do
          # Define relationships as needed
        end
      end

  ## Features Supported

  - `:create` - Create records
  - `:read` - Read records with filtering
  - `:update` - Update records
  - `:destroy` - Delete records
  - `:filter` - Filter queries
  - `:limit` - Limit results
  - `:select` - Select specific fields
  - `:multitenancy` - Tenant isolation by an attribute of the row, by the
    keyspace the statement is issued against, or by surfacing the tenant in
    the execution context
  - `:upsert` - Upsert records (INSERT IF NOT EXISTS with LWT)
  - `:update_query` - Bulk update via filtered queries
  - `:destroy_query` - Bulk delete via filtered queries
  - `:keyset` - Keyset pagination: a cursor identifies a row, and the page
    that follows it holds exactly the rows on the other side of it
  - `:distinct` - DISTINCT on partition key columns
  - `:sort` / `{:sort, _}` - ORDER BY on clustering columns
  - `:boolean_filter` - OR filter rewriting to IN where possible
  - `:nested_expressions` - Nested filter expressions
  - `{:filter_expr, _}` - Filter expression support
  - `:changeset_filter` - Changeset-based filtering
  - `:calculate` - In-memory calculations
  - `:action_select` - Action-specific select
  - `:async_engine` - Async engine support
  - `:bulk_create` - Batch INSERT operations
  - `:transact` - Transaction wrapper
  - `:composite_primary_key` - Composite primary key support
  - `{:aggregate, :count}` / `{:aggregate, :sum}` / `{:aggregate, :avg}` / `{:aggregate, :min}` / `{:aggregate, :max}` - Per-partition aggregate functions
  - `{:query_aggregate, :count}` / `{:query_aggregate, :sum}` / `{:query_aggregate, :avg}` / `{:query_aggregate, :min}` / `{:query_aggregate, :max}` - Query-level aggregate functions (`Ash.count/2`, `Ash.sum/2`, etc.)
  - `{:aggregate_relationship, _}` - Relationship aggregates, computed with a
    single grouped statement over the related table (the relationship types
    the grouped path serves are `belongs_to`, `has_many` and `has_one`)
  - `{:atomic, :update}` - Atomic updates via LWT (IF clauses)
  - `{:atomic, :upsert}` - Atomic upserts via LWT
  - `{:atomic, :create}` - Atomic creates

  ## Features NOT Supported

  - `:offset` - ScyllaDB has no OFFSET; use keyset pagination
  - `:expr_error` - Expression error handling not implemented
  - `:expression_calculation_sort` - Not supported
  - `:aggregate_filter` - Aggregate filtering not supported
  - `:aggregate_sort` - Aggregate sorting not supported
  - `:bulk_create_with_partial_success` - Bulk create is all-or-nothing
  - `:update_many` - Update-many not implemented
  - `:composite_type` - Composite types not supported
  - `:through_relationship` - Through relationships not supported
  - `:bulk_upsert_return_skipped` - Not supported
  - `:distinct_sort` - Not supported
  - `{:combine, :union}` / `{:combine, :union_all}` / `{:combine, :intersection}` - No combination queries
  - `{:lock, :for_update}` - Locking is a no-op
  - `{:join, _}` - No JOINs (use denormalization)
  - `{:lateral_join, _}` - No lateral joins
  - `{:filter_relationship, _}` - Relationship filtering not supported
  - `{:exists, :unrelated}` - Exists queries not supported
  - `{:aggregate, :unrelated}` - Unrelated aggregates not supported
  - `{:aggregate_relationship, _}` for a relationship of an unsupported type -
    The grouped aggregate path serves `belongs_to`, `has_many` and `has_one`;
    an aggregate over a relationship of any other type is not aggregatable
  - `{:query_aggregate, :list}` / `{:query_aggregate, :first}` / `{:query_aggregate, :exists}` / `{:query_aggregate, :custom}` - Only COUNT, SUM, AVG, MIN, MAX are supported
  - `{:aggregate, :list}` / `{:aggregate, :first}` / `{:aggregate, :exists}` / `{:aggregate, :custom}` - Only COUNT, SUM, AVG, MIN, MAX are supported
  - `{:aggregate, :unrelated}` - Unrelated aggregates not supported
  - `{:aggregate_relationship, _}` for a relationship of an unsupported type -
    The grouped aggregate path serves `belongs_to`, `has_many` and `has_one`;
    an aggregate over a relationship of any other type is not aggregatable

  ## Ash Query Extensions

  The following Ash 3.0+ query features are supported via Xandra:
  - `fragment/1+` — raw CQL injection: `fragment("col = ?", value)` passes through to Xandra directly
  - `now()`, `today()`, `ago(...)`, `from_now(...)` — evaluated client-side by Ash before reaching the data layer
  - `has(collection_col, value)` — maps to CQL `CONTAINS` on collection/set/list columns
  - `overlaps(collection_col, [a, b])` — maps to `col CONTAINS a OR col CONTAINS b` with ALLOW FILTERING
  - Arithmetic operators (`+`, `-`, `*`, `/`) — evaluated client-side by Ash
  - String functions (`concat`, `contains`, `starts_with`, `ends_with`, `string_length`, etc.) — maps to CQL `LIKE` where applicable
  - `if/3`, `is_nil/1`, `length/1`, `round/1`, `string_downcase/1`, `string_trim/1` — evaluated client-side by Ash

  ## Limitations

  Since ScyllaDB/Cassandra is a wide-column store, not all SQL features are supported:
  - No JOINs (use denormalization or multiple queries)
  - Expression calculations are done in Elixir post-processing (not in-database)
  - DISTINCT only works on partition key columns
  - Limited aggregation support
  - Combination queries (UNION/INTERSECT) are not supported
  - No transactions across partitions (lightweight transactions only)
  - Locking is a no-op (use LWT for conditional operations)
  - No complex WHERE clauses on non-primary key columns without secondary indexes
  - Cross-partition aggregates require materialized views
  - CQL ORDER BY only works on clustering columns within a partition, so a
    keyset-paginated read has to restrict the partition key
  - An offset is refused: ScyllaDB has no `OFFSET` clause
  - `SUM`, `AVG`, `MIN` and `MAX` have to name the field they are computed
    over — CQL has no `SUM(*)`

  ## Filtering with LIKE (`contains` / `starts_with` / `ends_with`)

  Ash's `contains/2`, `starts_with/2`, and `ends_with/2` are translated to CQL
  `LIKE`. In ScyllaDB, `LIKE` is only available on columns indexed with a
  SASI index (or a similar text index). A `LIKE` filter against an unindexed
  column will fail at query time rather than silently returning wrong results.
  If you rely on substring/prefix/suffix matching, declare a SASI index on the
  relevant column (e.g. via `secondary_index` with the appropriate index type)
  or expect the query to error.
  """

  @behaviour Ash.DataLayer
  @behaviour Ash.Extension

  # Ash discovers extensions for `mix ash.codegen` / `mix ash.migrate` / etc. by
  # scanning all modules that implement the `Spark.Dsl.Extension` behaviour.
  # The data layer module doubles as the extension (per Ash's own data layers),
  # so we declare it as a (section-less) Spark DSL extension here. The actual
  # callback logic lives in `AshScylla.Extension`, which this module forwards to.
  use Spark.Dsl.Extension, sections: []

  require Logger

  alias Ash.Actions.Helpers.Bulk
  alias Ash.Error.Changes.StaleRecord
  alias Ash.Resource.Identity
  alias Ash.Resource.Info
  alias Ash.Type.UUID
  alias AshScylla.DataLayer.Aggregates
  alias AshScylla.DataLayer.Batch
  alias AshScylla.DataLayer.Dsl
  alias AshScylla.DataLayer.FilterValidator
  alias AshScylla.DataLayer.Keyset
  alias AshScylla.DataLayer.QueryBuilder
  alias AshScylla.DataLayer.QueryOptimizer
  alias AshScylla.DataLayer.Resolution
  alias AshScylla.DataLayer.Types
  alias AshScylla.Error.ScyllaError
  alias AshScylla.Identifier
  alias AshScylla.Telemetry

  @dialyzer :no_match

  @compile {:inline, sanitize_identifier: 1}

  @default_query_timeout 30_000
  @default_batch_size 100
  @max_batch_size 1000

  @supported_features MapSet.new([
                        :create,
                        :read,
                        :update,
                        :destroy,
                        :filter,
                        :limit,
                        :select,
                        :multitenancy,
                        :bulk_create,
                        :upsert,
                        :update_query,
                        :destroy_query,
                        :distinct,
                        :keyset,
                        :boolean_filter,
                        :transact,
                        :composite_primary_key,
                        :changeset_filter,
                        :sort,
                        :calculate,
                        :action_select,
                        :nested_expressions,
                        :async_engine
                      ])

  # Query struct is owned by AshScylla.Query — this module operates on it.
  alias AshScylla.Query

  @type t :: Query.t()

  # ============================================================================
  # Required Callbacks
  # ============================================================================

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:atomic, :update}) do
    # LWT is supported - Ash will use it when resource has lwt: true
    true
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:atomic, :upsert}) do
    true
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:atomic, :create}) do
    true
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :upsert), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :keyset), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :boolean_filter), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :distinct), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :expression_calculation), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :lateral_join), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:aggregate, kind}) when kind in [:count, :sum, :avg, :min, :max],
    do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:aggregate, _}), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :update_query), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :destroy_query), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :lock), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:filter_expr, expr}), do: QueryBuilder.supported_filter_expr?(expr)

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:sort, _}), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :bulk_create), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :transact), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :composite_primary_key), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :changeset_filter), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :calculate), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :action_select), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :nested_expressions), do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :async_engine), do: true

  # ── Unsupported features ──────────────────────────────────────────────

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :offset), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :expr_error), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :expression_calculation_sort), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :aggregate_filter), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :aggregate_sort), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :bulk_create_with_partial_success), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :update_many), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :composite_type), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :through_relationship), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :bulk_upsert_return_skipped), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, :distinct_sort), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:combine, :union}), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:combine, :union_all}), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:combine, :intersection}), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:lock, :for_update}), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:join, _other_resource}) do
    false
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:lateral_join, _resources}) do
    false
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:filter_relationship, _relationship}) do
    false
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:exists, :unrelated}), do: false

  @impl Ash.DataLayer
  def can?(resource_or_dsl, :multitenancy) do
    # The data layer isolates a tenant by an attribute of the row, by the
    # keyspace the statement is issued against, or — for the `:context`
    # strategy — by surfacing the tenant in the execution context so that the
    # application can isolate it some other way.
    #
    # A resource that declares no strategy is not multitenant at all, so the
    # capability is not claimed for it.
    if is_atom(resource_or_dsl) and Info.resource?(resource_or_dsl) do
      case effective_multitenancy_strategy(resource_or_dsl) do
        nil -> false
        strategy -> strategy in [:context, :attribute, :keyspace]
      end
    else
      true
    end
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:aggregate_relationship, relationship}) do
    # The relationship aggregate is computed with a single grouped statement
    # over the related table, which serves the relationship types whose
    # foreign key can be compared with the read's own keys. A relationship of
    # any other type is not aggregatable, and saying so here means Ash
    # refuses the declaration instead of building an aggregate that cannot be
    # computed.
    case relationship do
      %{type: type} when is_atom(type) -> Aggregates.supported_relationship?(relationship)
      _other -> true
    end
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:query_aggregate, kind})
      when kind in [:count, :sum, :avg, :min, :max],
      do: true

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, {:query_aggregate, _kind}), do: false

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, feature) when is_atom(feature) do
    MapSet.member?(@supported_features, feature)
  end

  @impl Ash.DataLayer
  def can?(_resource_or_dsl, _other) do
    false
  end

  @impl Ash.DataLayer
  @spec data_layer_keyset_by_default?() :: true
  def data_layer_keyset_by_default? do
    true
  end

  @impl Ash.DataLayer
  @spec return_query(t(), Ash.Resource.t()) :: {:ok, t()}
  def return_query(data_layer_query, _resource) do
    {:ok, data_layer_query}
  end

  @impl Ash.DataLayer
  @spec resource_to_query(Ash.Resource.t(), Ash.Domain.t()) :: t()
  def resource_to_query(resource, domain) do
    # Use the fully-qualified table (keyspace.table) so read queries carry the
    # keyspace explicitly. This is required for Xandra.Cluster (and for
    # connections whose startup `USE` was not applied), where an unqualified
    # table name relies on a session keyspace that only exists on a single
    # pooled connection.
    table = qualified_table(resource, domain)

    %Query{
      resource: resource,
      repo: repo(resource),
      table: table,
      filters: []
    }
  end

  @impl Ash.DataLayer
  @spec create(Ash.Resource.t(), Ash.Changeset.t()) :: {:ok, Ash.Resource.t()} | {:error, term()}
  def create(resource, changeset) do
    repo = repo(resource)

    changeset
    |> changeset_to_insert_attrs(resource)
    |> apply_tenant(changeset, resource)
    |> do_insert(resource, repo, changeset.tenant)
  end

  @impl Ash.DataLayer
  @spec update(Ash.Resource.t(), Ash.Changeset.t()) :: {:ok, Ash.Resource.t()} | {:error, term()}
  def update(resource, changeset) do
    repo = repo(resource)

    changeset
    |> changeset_to_update_attrs(resource)
    |> do_update(changeset, resource, repo)
  end

  @impl Ash.DataLayer
  @spec prefer_transaction?(Ash.Resource.t()) :: boolean()
  def prefer_transaction?(resource) do
    # ScyllaDB supports lightweight transactions (LWT) but not full ACID transactions.
    # Only prefer transaction mode when LWT is enabled — and when the repository
    # does not disable lightweight transactions.
    Dsl.lwt(resource) == true and not repo_flag?(resource, :disable_lwt?)
  end

  @impl Ash.DataLayer
  @spec prefer_transaction_for_atomic_updates?(Ash.Resource.t()) :: boolean()
  def prefer_transaction_for_atomic_updates?(resource) do
    Dsl.lwt(resource) == true and not repo_flag?(resource, :disable_lwt?) and
      not repo_flag?(resource, :disable_atomic_actions?)
  end

  # Reads a switch the repository configures (`disable_lwt?`,
  # `disable_atomic_actions?`).
  @spec repo_flag?(module(), :disable_atomic_actions? | :disable_lwt?) :: boolean()
  defp repo_flag?(resource, flag) do
    case repo_for(resource) do
      repo when is_atom(repo) ->
        if function_exported?(repo, flag, 0), do: apply(repo, flag, []) == true, else: false

      _ ->
        false
    end
  rescue
    _ -> false
  end

  @impl Ash.DataLayer
  @spec in_transaction?(Ash.Resource.t()) :: false
  def in_transaction?(_resource) do
    # ScyllaDB doesn't have a traditional transaction state.
    # LWT operations are atomic but not part of a multi-statement transaction.
    false
  end

  @impl Ash.DataLayer
  @spec transaction(Ash.Resource.t(), function(), timeout() | nil, term()) ::
          {:ok, term()} | {:error, term()}
  def transaction(_resource, func, _timeout \\ nil, _reason \\ %{type: :custom, metadata: %{}}) do
    # ScyllaDB doesn't support multi-statement transactions.
    # We execute the function directly and wrap errors.
    # For LWT operations, individual statements are already atomic.
    result = func.()
    {:ok, result}
  rescue
    e -> {:error, Ash.Error.to_ash_error(e, __STACKTRACE__)}
  end

  @impl Ash.DataLayer
  @spec rollback(Ash.Resource.t(), term()) :: :ok
  def rollback(_resource, _reason) do
    # ScyllaDB doesn't support rollback of multi-statement transactions.
    # Individual LWT operations are atomic and don't need rollback.
    :ok
  end

  @impl Ash.DataLayer
  @spec destroy(Ash.Resource.t(), Ash.Changeset.t()) :: :ok | {:error, term()}
  def destroy(resource, changeset) do
    repo = repo(resource)

    case do_delete(changeset, resource, repo) do
      :ok -> :ok
      {:error, _} = error -> error
    end
  end

  @impl Ash.DataLayer
  @spec run_query(t(), Ash.Resource.t()) :: {:ok, [Ash.Resource.t()]} | {:error, term()}
  def run_query(data_layer_query, resource) do
    %Query{filters: filters} = data_layer_query

    Logger.debug(fn -> "AshScylla: Data Layer query #{inspect(data_layer_query)}" end)
    Logger.debug(fn -> "AshScylla: Filter query: #{inspect(filters)}" end)

    # Validate filters to prevent ALLOW FILTERING anti-pattern
    FilterValidator.validate_filters(resource, filters)

    # Validate EXISTS filters: they name a column, and an unknown column
    # would otherwise reach the server as an unhelpful "unconfigured column".
    FilterValidator.validate_exists_filters(resource, filters)

    # Resolve the keyset cursor (when the read is paginated by one) into the
    # clause that selects the rows on the requested side of it.
    with {:ok, data_layer_query} <- apply_keyset(data_layer_query, resource) do
      # A paginated read asks for one row more than the page holds, so that
      # it can tell whether the page it returns is the last one.
      data_layer_query = fetch_one_more(data_layer_query)

      # Build the optimized query with filters, sorts, limit, offset
      case QueryBuilder.build_optimized_query(data_layer_query) do
        {:error, {:unknown_filter, unknown}} ->
          unknown_filter_error!(unknown)

        {:ok, {query, params}} ->
          execute_single_query(data_layer_query, resource, {query, params})
      end
    end
  rescue
    e in [AshScylla.Error] ->
      # Handle OR split: CQL has no OR, so split into two queries and merge
      case e do
        %AshScylla.Error{or_split: {left, right}} ->
          query = data_layer_query
          left_query = %{query | filters: [left]}
          right_query = %{query | filters: [right]}

          with {:ok, left_records} <- run_query(left_query, resource),
               {:ok, right_records} <- run_query(right_query, resource) do
            # Merge and deduplicate by the resource's primary key
            pkey = Info.primary_key(resource)

            merged =
              (left_records ++ right_records)
              |> Enum.uniq_by(&Map.take(&1, pkey))

            {:ok, merged}
          end

        _ ->
          reraise(e, __STACKTRACE__)
      end

    e ->
      handle_result({:error, e})
  end

  # Resolves the keyset cursor of a paginated read into the clause that
  # selects the rows on the requested side of it.
  #
  # A read that carries no cursor is returned unchanged.
  @spec apply_keyset(t(), Ash.Resource.t()) :: {:ok, t()} | {:error, term()}
  defp apply_keyset(%Query{keyset: nil} = data_layer_query, _resource),
    do: {:ok, data_layer_query}

  # The first page of a paginated read carries no cursor. Its rows still have
  # to come back in order, which means the partition key has to be restricted
  # by the query itself.
  defp apply_keyset(%Query{keyset: %{cursor: nil}, filters: filters} = data_layer_query, resource) do
    with :ok <- ensure_pagination_mode(resource),
         :ok <- ensure_partition_restricted(resource, filters) do
      {:ok, %{data_layer_query | keyset_clause: nil}}
    else
      {:error, error} -> {:error, error}
    end
  end

  defp apply_keyset(%Query{keyset: keyset, sorts: sorts} = data_layer_query, resource) do
    with :ok <- ensure_pagination_mode(resource),
         {:ok, clause} <- Keyset.resolve(keyset, resource, sorts) do
      {:ok, %{data_layer_query | keyset_clause: clause}}
    else
      {:error, error} -> {:error, error}
    end
  end

  # A resource that declares the `:offset` pagination mode cannot be paginated
  # by a keyset: ScyllaDB has no `OFFSET` clause.
  #
  # The mode a resource declares is honoured — a read that cannot be paginated
  # the way the resource asks for is refused, rather than paginated in a way
  # the resource did not ask for.
  @spec ensure_pagination_mode(module()) :: :ok | {:error, AshScylla.Error.t()}
  defp ensure_pagination_mode(resource) do
    case Dsl.pagination(resource) do
      :offset ->
        {:error,
         AshScylla.Error.exception(
           message:
             "#{inspect(resource)} declares the `:offset` pagination mode, but ScyllaDB has no " <>
               "`OFFSET` clause: a read of it cannot be paginated by an offset. Declare the " <>
               "`:token` pagination mode and read the pages with a keyset cursor."
         )}

      _other ->
        :ok
    end
  end

  # ScyllaDB can only order the rows of a single partition: the partition key
  # has to be restricted by an equality (or an IN). A cursor restricts the
  # partition it belongs to, so only the first page of a paginated read needs
  # the query to do it.
  #
  # A read that cannot be ordered is refused with an explicit error rather
  # than answered with a page whose rows are in an arbitrary order — which
  # would repeat and skip rows from one page to the next.
  @spec ensure_partition_restricted(Ash.Resource.t(), list()) ::
          :ok | {:error, AshScylla.Error.t()}
  defp ensure_partition_restricted(resource, filters) do
    case Keyset.partition_key_restricted?(resource, filters) do
      true ->
        :ok

      false ->
        {:error,
         AshScylla.Error.exception(
           message:
             "A keyset-paginated read of #{inspect(resource)} cannot be ordered. " <>
               "ScyllaDB can only order the rows of a single partition, so the partition key " <>
               "has to be restricted by an equality (or an IN) — by a filter on the query, " <>
               "or by the partition key of the cursor. The first page of a paginated read " <>
               "has no cursor, so the query itself has to restrict " <>
               "#{inspect(Dsl.partition_key(resource))}."
         )}
    end
  end

  # A paginated read asks the server for one row more than the page holds.
  # The extra row is what tells the page that more rows follow it, so that
  # the cursor of the page can be handed to the client.
  @spec fetch_one_more(t()) :: t()
  defp fetch_one_more(%Query{keyset: nil} = data_layer_query), do: data_layer_query

  defp fetch_one_more(%Query{limit: limit} = data_layer_query) when is_integer(limit) do
    %{data_layer_query | limit: limit + 1}
  end

  defp fetch_one_more(data_layer_query), do: data_layer_query

  defp execute_single_query(data_layer_query, resource, {query, params}) do
    %Query{
      repo: repo,
      table: table,
      filters: filters,
      sorts: sorts,
      limit: limit,
      keyset: keyset
    } = data_layer_query

    # The page holds `page_limit` rows; the statement asks for one more, so
    # that the page can tell whether it is the last one.
    page_limit = page_limit(limit, keyset)

    # Detect if ORDER BY was dropped due to secondary index scan
    order_dropped? =
      resource != nil and sorts != [] and sorts != nil and
        QueryBuilder.secondary_index_scan?(resource, filters)

    opts = build_query_opts(resource, data_layer_query)

    Logger.debug(fn -> "AshScylla: Executing run_query on #{table}" end)
    Logger.debug(fn -> "AshScylla: Final query: #{inspect(query)}" end)
    Logger.debug(fn -> "AshScylla: Final params: #{inspect(params)}" end)

    result =
      Telemetry.span(resource, :read, query, fn ->
        case fetch_all_rows(repo, query, params, opts, limit) do
          {:ok, rows, columns} ->
            names = if is_list(columns), do: column_names(columns), else: nil
            records = Enum.map(rows, &to_ash_record(&1, resource, names))
            records = maybe_apply_in_memory_sort(records, sorts, order_dropped?)
            {records, more?} = split_at_limit(records, page_limit)
            {:ok, records, more?}

          error ->
            handle_result(error)
        end
      end)

    case result do
      {:ok, records, more?} ->
        %Query{context: context, keyset: keyset, sorts: sorts} = data_layer_query
        aggregates = Map.get(context, :aggregates, [])
        records = apply_calculations(records, context, resource)
        records = attach_aggregates(records, aggregates, resource, repo, opts)
        records = attach_keyset_cursors(records, keyset, sorts, resource, more?)
        {:ok, records}

      {:error, _} = error ->
        error
    end
  end

  # The number of rows a page holds, as opposed to the number of rows the
  # statement asks for. A paginated read fetches one row more than the page
  # holds, so that it can tell whether the page is the last one.
  @spec page_limit(pos_integer() | nil, map() | nil) :: pos_integer() | nil
  defp page_limit(limit, _keyset), do: limit

  # Splits the fetched rows into the page and the answer to "are there more
  # rows after this page?".
  #
  # A paginated read asks the server for one row more than the page holds,
  # so the extra row is what tells the page that it is not the last one.
  @spec split_at_limit(list(), pos_integer() | nil) :: {list(), boolean()}
  defp split_at_limit(records, nil), do: {records, false}

  defp split_at_limit(records, limit) when is_integer(limit) and limit >= 0 do
    if length(records) > limit do
      {Enum.take(records, limit), true}
    else
      {records, false}
    end
  end

  defp split_at_limit(records, _limit), do: {records, false}

  # Attaches the cursor of each record to the record's metadata.
  #
  # Ash builds the cursor of a page from the metadata of its records, so a
  # data layer that paginates by keyset has to provide it. The cursor of the
  # *last* record of a page is what tells Ash whether the page is the last
  # one, so that record only carries a cursor when there are more rows on the
  # side the page was read from.
  @spec attach_keyset_cursors(list(), term(), list(), Ash.Resource.t(), boolean()) :: list()
  defp attach_keyset_cursors([], _keyset, _sorts, _resource, _more?), do: []

  defp attach_keyset_cursors(records, _keyset, sorts, resource, more?) do
    # The cursor encodes the values of the *sorted* columns, so it has to be
    # built from the query's sort — the same sort the cursor was decoded
    # against.
    sort_pairs = Keyset.sort_pairs(sorts, resource)

    records = Ash.Page.Keyset.data_with_keyset(records, resource, sort_pairs)

    if more? do
      records
    else
      drop_last_cursor(records)
    end
  end

  # Removes the cursor of the last record of a page.
  #
  # A page that has no more rows after it is the last page, and Ash reads the
  # cursor of the last record as the answer to "are there more rows?".
  @spec drop_last_cursor([struct()]) :: list()
  defp drop_last_cursor(records) do
    case List.pop_at(records, -1) do
      {nil, _rest} ->
        records

      {record, rest} ->
        metadata = Map.get(record, :__metadata__, %{})
        rest ++ [Map.put(record, :__metadata__, Map.delete(metadata, :keyset))]
    end
  end

  # Fetches every row the statement matches.
  #
  # A read must observe the complete result set: CQL's `LIMIT` applies to the
  # statement, not to the page the driver happens to receive, so a result that
  # spans several server pages used to be truncated at the first one. The
  # page-draining path (`AshScylla.Connection.query_all/4`) follows every
  # page instead.
  #
  # A repository that does not implement `query_all/3` (a test double, for
  # instance) still works — it simply returns the single page it produces.
  @spec fetch_all_rows(module(), String.t(), list(), keyword(), pos_integer() | nil) ::
          {:ok, list(), list() | nil} | {:error, term()}
  defp fetch_all_rows(repo, query, params, opts, limit) do
    # `function_exported?/3` does not load the module: a repo that has not
    # been touched yet would look like it lacks `query_all/3`, and the read
    # would silently return only the first server page.
    if Code.ensure_loaded?(repo) and function_exported?(repo, :query_all, 3) do
      opts = if is_integer(limit), do: Keyword.put(opts, :max_rows, limit), else: opts

      case repo.query_all(query, params, opts) do
        {:ok, %{rows: rows} = page} when is_list(rows) ->
          {:ok, rows, Map.get(page, :columns)}

        {:ok, rows} when is_list(rows) ->
          {:ok, rows, nil}

        {:error, _} = error ->
          error
      end
    else
      case repo.query(query, params, opts) do
        {:ok, %Xandra.Page{content: content, columns: columns}} ->
          {:ok, content || [], columns}

        {:error, _} = error ->
          error
      end
    end
  end

  # When ORDER BY is dropped due to secondary index scan, apply sorting in-memory
  # to compensate. This is not ideal for large result sets but ensures correctness.
  defp maybe_apply_in_memory_sort(records, sorts, true) do
    sort_keys =
      Enum.map(sorts, fn
        {field, _direction} when is_atom(field) -> field
        field when is_atom(field) -> field
        %{field: field} -> field
      end)

    Enum.sort_by(records, fn record ->
      Enum.map(sort_keys, fn sort_field ->
        value = Map.get(record, sort_field)
        # Ensure nil values sort last
        {value == nil, value}
      end)
    end)
  end

  defp maybe_apply_in_memory_sort(records, _, false), do: records

  # ============================================================================
  # Optional Callbacks - Filter
  # ============================================================================

  @impl Ash.DataLayer
  @spec filter(t(), term(), Ash.Resource.t()) :: {:ok, t()}
  def filter(data_layer_query, filter, _resource) do
    %Query{filters: filters} = data_layer_query
    {:ok, %{data_layer_query | filters: [maybe_rewrite_or_to_in(filter) | filters]}}
  end

  # Rewrites a 2-way OR of equality predicates on the same column into a single
  # IN filter, since CQL does not support OR. Returns the rewritten filter (with
  # an `:operator` key) or the original filter when no rewrite applies.
  @doc false
  @spec maybe_rewrite_or_to_in(term()) :: term()
  def maybe_rewrite_or_to_in(%{op: :or, left: left, right: right} = filter) do
    case QueryBuilder.rewrite_or_to_in(left, right) do
      {:ok, {field_name, values}} ->
        %{
          operator: :in,
          left: %{name: field_name},
          right: %{value: values}
        }

      :error ->
        filter
    end
  end

  def maybe_rewrite_or_to_in(filter), do: filter

  # ============================================================================
  # Optional Callbacks - Sort
  # ============================================================================

  @impl Ash.DataLayer
  @spec sort(t(), term(), Ash.Resource.t()) :: {:ok, t()}
  def sort(data_layer_query, sort, _resource) do
    %Query{sorts: sorts} = data_layer_query

    {:ok, %{data_layer_query | sorts: sort ++ sorts}}
  end

  # ============================================================================
  # Optional Callbacks - Limit/Offset
  # ============================================================================

  @impl Ash.DataLayer
  @spec limit(t(), pos_integer(), Ash.Resource.t()) :: {:ok, t()}
  def limit(data_layer_query, limit, _resource) do
    {:ok, %{data_layer_query | limit: limit}}
  end

  @impl Ash.DataLayer
  @spec offset(t(), non_neg_integer() | nil, Ash.Resource.t()) :: {:ok, t()}
  def offset(data_layer_query, offset, _resource) when offset in [nil, 0] do
    # An offset of zero is the same as no offset at all: the first page of
    # the result set.
    {:ok, data_layer_query}
  end

  def offset(_data_layer_query, offset, resource) do
    mode = if resource, do: Dsl.pagination(resource), else: nil

    raise AshScylla.Error,
      message:
        "AshScylla: OFFSET #{inspect(offset)} is not supported — ScyllaDB/Cassandra has " <>
          "no OFFSET clause, so an offset could not be applied to the statement. Use " <>
          "keyset pagination instead: read a page with a `limit` and pass the cursor of " <>
          "the last record back as `after:` (or `before:`) to read the next (or previous) one." <>
          declared_pagination_mode(mode)
  end

  # A note about the pagination mode the resource declares, for the error that
  # refuses an offset.
  @spec declared_pagination_mode(nil | :offset | :token) :: String.t()
  defp declared_pagination_mode(nil), do: ""

  defp declared_pagination_mode(mode) do
    " The resource declares the `#{inspect(mode)}` pagination mode."
  end

  # ============================================================================
  # Optional Callbacks - Select
  # ============================================================================

  @impl Ash.DataLayer
  @spec select(t(), list(atom()), Ash.Resource.t()) :: {:ok, t()}
  def select(data_layer_query, select, _resource) do
    {:ok, %{data_layer_query | select: select}}
  end

  # ============================================================================
  # Optional Callbacks - Multitenancy
  # ============================================================================

  @impl Ash.DataLayer
  @spec set_tenant(Ash.Resource.t(), t(), term()) :: {:ok, t()}
  def set_tenant(resource, data_layer_query, tenant) do
    if is_nil(resource) do
      {:ok, %{data_layer_query | tenant: tenant}}
    else
      case effective_multitenancy_strategy(resource) do
        :context ->
          # The tenant is not a row-level attribute; it is surfaced in the
          # execution context so that a deployment which separates the tenants
          # some other way — by keyspace, for instance — can select on it.
          {:ok,
           %{
             data_layer_query
             | tenant: tenant,
               context: Map.put(data_layer_query.context || %{}, :tenant, tenant)
           }}

        :keyspace ->
          # The tenant selects the keyspace the statements are issued against.
          {:ok,
           %{
             data_layer_query
             | tenant: tenant,
               table: qualified_table(resource, nil, tenant),
               context: Map.put(data_layer_query.context || %{}, :tenant, tenant)
           }}

        :attribute ->
          attribute = multitenancy_attribute(resource)

          if attribute do
            filter(
              data_layer_query,
              %{name: attribute, op: :eq, right: %{value: tenant}},
              resource
            )
          else
            {:ok, %{data_layer_query | tenant: tenant}}
          end

        _other ->
          {:ok, %{data_layer_query | tenant: tenant}}
      end
    end
  end

  # The multitenancy strategy a resource declares.
  #
  # The data layer's own `scylla` declaration wins — it is the only way to
  # declare the `:keyspace` strategy, which Ash's own multitenancy DSL does
  # not know about.
  @spec effective_multitenancy_strategy(module()) :: atom() | nil
  def effective_multitenancy_strategy(resource) do
    case Dsl.multitenancy(resource) do
      %{strategy: strategy} -> strategy
      _ -> Info.multitenancy_strategy(resource)
    end
  end

  # The attribute a resource isolates its rows by.
  @spec multitenancy_attribute(module()) :: atom() | nil
  def multitenancy_attribute(resource) do
    case Dsl.multitenancy(resource) do
      %{attribute: attribute} when not is_nil(attribute) -> attribute
      _ -> Info.multitenancy_attribute(resource)
    end
  end

  @impl Ash.DataLayer
  @spec set_context(Ash.Resource.t(), t(), map()) :: {:ok, t()}
  def set_context(resource, data_layer_query, context) do
    %Query{context: existing} = data_layer_query
    merged = Map.merge(existing || %{}, context)

    # Ash puts the requested keyset cursor into the query context
    # (`context.data_layer.keyset_opts`) when it delegates keyset pagination
    # to the data layer. The cursor is picked up here so that the query
    # struct carries it — and its direction — for the rest of the pipeline.
    #
    # A paginated read that carries no cursor is picked up as well: its rows
    # still have to come back in order, so the data layer has to know that the
    # read is a paginated one.
    keyset = Keyset.from_context(merged)

    # The columns an aggregate read is grouped by. A grouped aggregate read
    # asks for one result per group, so the grouping is part of the statement
    # the query builder builds.
    group_by = Map.get(merged, :group_by)

    data_layer_query = %{
      data_layer_query
      | context: merged,
        keyset: keyset,
        group_by: normalize_group_by(group_by)
    }

    # A resource whose tenants are separated by keyspace: the tenant selects
    # the keyspace the statements are issued against. Ash only hands the
    # tenant to `set_tenant/3` for the strategies it knows about, so the
    # tenant is taken from the query's context here.
    apply_keyspace_tenant(resource, data_layer_query, merged)
  end

  # Applies the tenant of a request to a resource whose tenants are separated
  # by keyspace.
  @spec apply_keyspace_tenant(term(), t(), map()) :: {:ok, t()}
  defp apply_keyspace_tenant(resource, data_layer_query, context) do
    with true <- not is_nil(resource),
         :keyspace <- effective_multitenancy_strategy(resource),
         tenant when not is_nil(tenant) <- tenant_from_context(context) do
      {:ok,
       %{
         data_layer_query
         | tenant: tenant,
           table: qualified_table(resource, nil, tenant),
           context: Map.put(data_layer_query.context || %{}, :tenant, tenant)
       }}
    else
      _other -> {:ok, data_layer_query}
    end
  end

  # The tenant of a request, as the query's context carries it.
  @spec tenant_from_context(map()) :: term()
  defp tenant_from_context(context) do
    get_in(context, [:private, :tenant])
  end

  # The grouping of an aggregate read: a list of columns.
  @spec normalize_group_by(term()) :: list(atom()) | nil
  defp normalize_group_by(nil), do: nil
  defp normalize_group_by(group_by) when is_list(group_by), do: group_by
  defp normalize_group_by(group_by), do: List.wrap(group_by)

  @impl Ash.DataLayer
  @spec transform_query(Ash.Query.t()) :: Ash.Query.t()
  def transform_query(query) do
    # Apply base_filter from DSL configuration if present
    resource = query.resource
    base_filter = Dsl.base_filter(resource)

    # The base filter constrains every read of the resource, so it has to be
    # queryable in the same way as any other filter. Validating it here
    # means a resource that declares an unindexed base filter fails with an
    # actionable message instead of silently scanning.
    FilterValidator.validate_base_filter(resource)

    query =
      if base_filter do
        Ash.Query.do_filter(query, base_filter)
      else
        query
      end

    # Apply default_context from DSL configuration if present
    default_context = Dsl.default_context(resource)

    if default_context do
      Ash.Query.set_context(query, default_context)
    else
      query
    end
  end

  @impl Ash.DataLayer
  @spec bulk_create(Ash.Resource.t(), Enumerable.t(Ash.Changeset.t()), map()) ::
          :ok | {:ok, Enumerable.t(Ash.Resource.t())} | {:error, term()}
  def bulk_create(resource, changesets, opts) do
    opts = normalize_bulk_options(opts)
    repo = repo(resource)
    ttl = Dsl.ttl(resource)
    consistency = Dsl.consistency(resource)
    sanitized_table = qualified_table(resource)

    batch_size =
      opts
      |> Keyword.get(:batch_size, @default_batch_size)
      |> min(@max_batch_size)

    return_records? = Keyword.get(opts, :return_records?, true)

    statements =
      changesets
      |> Enum.map(fn changeset ->
        attrs = changeset_to_insert_attrs(changeset, resource)
        build_insert_statement(sanitized_table, attrs, ttl, resource)
      end)

    opts =
      []
      |> maybe_put(:consistency, consistency)

    Logger.debug(fn -> "AshScylla: Bulk creating records in table #{source(resource)}" end)

    result =
      statements
      |> chunk_statements(batch_size)
      |> Enum.reduce_while(:ok, fn chunk, _acc ->
        case Batch.batch_insert(repo, chunk, opts) do
          :ok -> {:cont, :ok}
          {:ok, _} -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)

    case result do
      :ok when return_records? -> {:ok, stream_bulk_records(changesets, resource)}
      :ok -> {:ok, []}
      {:error, error} -> handle_result({:error, error})
    end
  end

  @spec upsert(Ash.Resource.t(), Ash.Changeset.t()) ::
          {:ok, Ash.Resource.t()} | {:error, term()}
  def upsert(resource, changeset) do
    upsert(resource, changeset, Info.primary_key(resource))
  end

  @impl Ash.DataLayer
  @spec upsert(Ash.Resource.t(), Ash.Changeset.t(), list(atom)) ::
          {:ok, Ash.Resource.t()} | {:error, term()}
  def upsert(resource, changeset, fields) do
    repo = repo(resource)
    attrs = changeset_to_insert_attrs(changeset, resource)
    do_upsert(attrs, changeset, resource, repo, fields: fields)
  end

  @impl Ash.DataLayer
  @spec upsert(Ash.Resource.t(), Ash.Changeset.t(), list(atom), Ash.Resource.Identity.t() | nil) ::
          {:ok, Ash.Resource.t()} | {:error, term()}
  def upsert(resource, changeset, fields, identity) do
    # The identity names the columns that identify the row the upsert
    # matches. CQL's conditional insert can only match on the primary key, so
    # an identity that names other columns is refused rather than silently
    # matched on the primary key instead.
    case identity_fields(identity) do
      nil ->
        upsert(resource, changeset, fields)

      fields ->
        primary_key = Info.primary_key(resource)

        if Enum.sort(fields) == Enum.sort(primary_key) do
          repo = repo(resource)
          attrs = changeset_to_insert_attrs(changeset, resource)
          do_upsert(attrs, changeset, resource, repo, fields: fields, identity: identity)
        else
          raise AshScylla.Error,
            message:
              "The identity #{inspect(identity.name)} of #{inspect(resource)} names " <>
                "the columns #{inspect(fields)}, but a ScyllaDB upsert can only match on the " <>
                "primary key #{inspect(primary_key)}. Declare the identity over the primary " <>
                "key, or use a plain upsert."
        end
    end
  end

  # The columns an identity names.
  #
  # Ash resolves the identity for a request into an `Ash.Resource.Identity`
  # struct, which carries the identity's columns in `:keys`. A value that is
  # not such an identity names no columns, and the upsert falls back to the
  # plain path.
  @spec identity_fields(Ash.Resource.Identity.t() | nil) :: list(atom()) | nil
  defp identity_fields(%Identity{keys: keys}) when is_list(keys) and keys != [], do: keys
  defp identity_fields(_identity), do: nil

  @impl Ash.DataLayer
  @spec source(Ash.Resource.t()) :: String.t()
  def source(resource) do
    # Cache the resolved table name per resource to avoid repeated Module.get_attribute calls.
    # This function is called multiple times per request (create, update, delete, fetch).
    case Process.get({__MODULE__, :source, resource}) do
      nil ->
        resolved = resolve_table_name(resource)
        Process.put({__MODULE__, :source, resource}, resolved)
        resolved

      cached ->
        cached
    end
  rescue
    ArgumentError ->
      # Only the specific ArgumentError from an unset module attribute is expected
      # here; any other exception is a real bug and should propagate.
      resolve_table_name(resource)
  end

  # Resolves the table name for a resource, using domain-prefixed names to avoid
  # collisions when multiple domains have resources with the same name.
  # e.g. Games.Stats -> "games_stats", OfflineGame.Stats -> "offline_game_stats"
  @doc false
  @spec resolve_table_name(module()) :: String.t()
  def resolve_table_name(resource) do
    Resolution.table_name(resource, Info.domain(resource))
  end

  # ============================================================================
  # Optional Callbacks - Bulk Update / Delete / Distinct / Lock / Combination
  # ============================================================================

  @impl Ash.DataLayer
  @spec update_query(
          t(),
          Ash.Changeset.t(),
          Ash.Resource.t(),
          Ash.DataLayer.bulk_update_options()
        ) ::
          :ok
          | {:ok, Enumerable.t(Ash.Resource.Record.t())}
          | {:error, term()}
  def update_query(data_layer_query, changeset, resource, _opts) do
    repo = repo(resource)
    opts = build_opts(resource, changeset.tenant, :update)
    sanitized_table = qualified_table(resource, nil, changeset.tenant)
    attrs = changeset_to_update_attrs(changeset, resource)

    {set_clauses, set_values} = build_set_clauses(attrs, resource)

    case build_where_result(data_layer_query, changeset, resource) do
      {:error, {:unknown_filter, unknown}} ->
        unknown_filter_error!(unknown)

      {:ok, {where_clause, where_params}} ->
        # CQL does not allow UPDATE without a SET clause — skip when no attrs changed.
        if set_clauses == [] do
          Logger.debug(fn ->
            "AshScylla: update_query: no attribute changes, skipping UPDATE and returning existing records"
          end)

          run_query(data_layer_query, resource)
        else
          # A write applies the time-to-live the resource declares, so an
          # update gives the row a fresh one.
          ttl = Dsl.ttl(resource)

          query =
            IO.iodata_to_binary([
              "UPDATE ",
              sanitized_table,
              if(ttl, do: [" USING TTL ", to_string(ttl)], else: []),
              " SET ",
              Enum.join(set_clauses, ", "),
              " WHERE ",
              where_clause
            ])

          Logger.debug(fn -> "AshScylla: Executing bulk UPDATE on #{sanitized_table}" end)

          with {:ok, _} <- handle_result(repo.query(query, set_values ++ where_params, opts)) do
            run_query(data_layer_query, resource)
          end
        end
    end
  end

  @impl Ash.DataLayer
  @spec destroy_query(
          t(),
          Ash.Changeset.t(),
          Ash.Resource.t(),
          Ash.DataLayer.bulk_update_options()
        ) ::
          :ok
          | {:ok, Enumerable.t(Ash.Resource.Record.t())}
          | {:error, term()}
          | {:error, :no_rollback, term()}
  def destroy_query(data_layer_query, changeset, resource, _opts) do
    repo = repo(resource)
    opts = build_opts(resource, changeset.tenant, :destroy)
    sanitized_table = qualified_table(resource, nil, changeset.tenant)

    %Query{filters: filters} = data_layer_query

    case build_where_result(data_layer_query, changeset, resource) do
      {:error, {:unknown_filter, unknown}} ->
        unknown_filter_error!(unknown)

      {:ok, {where_clause, where_params}} ->
        needs_allow_filtering = needs_allow_filtering?(resource, filters)

        query =
          IO.iodata_to_binary([
            "DELETE FROM ",
            sanitized_table,
            " WHERE ",
            where_clause,
            if(needs_allow_filtering, do: " ALLOW FILTERING", else: "")
          ])

        Logger.debug(fn -> "AshScylla: Executing bulk DELETE on #{sanitized_table}" end)

        with {:ok, _} <- handle_result(repo.query(query, where_params, opts)), do: :ok
    end
  end

  @impl Ash.DataLayer
  @spec distinct(t(), list(atom()), Ash.Resource.t()) :: {:ok, t()} | {:error, term()}
  def distinct(data_layer_query, distinct_columns, resource) do
    pk_columns =
      resource
      |> Info.attributes()
      |> Enum.filter(& &1.primary_key?)
      |> Enum.map(& &1.name)

    all_pk? = Enum.all?(distinct_columns, &(&1 in pk_columns))

    if all_pk? do
      # The distinct columns are stored in their own field: the query builder
      # turns them into a `SELECT DISTINCT`, which is a different statement
      # from a plain `SELECT` of the same columns.
      %Query{distinct: existing} = data_layer_query
      distinct = ((existing || []) ++ distinct_columns) |> Enum.uniq()
      {:ok, %{data_layer_query | distinct: distinct}}
    else
      {:error,
       ScyllaError.from_error(
         "DISTINCT on non-partition-key columns is not supported in ScyllaDB/Cassandra. " <>
           "Distinct columns: #{inspect(distinct_columns)}. " <>
           "Partition key columns: #{inspect(pk_columns)}. " <>
           "Consider using a materialized view instead."
       )}
    end
  end

  @impl Ash.DataLayer
  @spec lock(t(), term(), Ash.Resource.t()) :: {:ok, t()}
  def lock(data_layer_query, _lock_type, _resource) do
    # ScyllaDB/Cassandra doesn't support row-level locking.
    # LWT (Lightweight Transactions) are handled via atomic updates instead.
    {:ok, data_layer_query}
  end

  @impl Ash.DataLayer
  @spec combination_of(
          [{:intersection, t()} | {:union, t()} | {:union_all, t()}],
          Ash.Resource.t(),
          Ash.Domain.t()
        ) :: {:error, AshScylla.Error.ScyllaError.t()}
  def combination_of(_combinations, _resource, _domain) do
    {:error,
     ScyllaError.from_error(
       "Combination queries (UNION/INTERSECT) are not supported in ScyllaDB/Cassandra. " <>
         "Ash will fall back to in-memory combination of separate query results."
     )}
  end

  # ============================================================================
  # Optional Callbacks - Aggregates
  # ============================================================================

  @impl Ash.DataLayer
  @spec add_aggregate(t(), Ash.Query.Aggregate.t(), Ash.Resource.t()) :: {:ok, t()}
  def add_aggregate(data_layer_query, aggregate, _resource) do
    # The aggregate is stored on the query struct — where the query builder
    # picks it up — and in the context, where the read path finds it again.
    %Query{context: context} = data_layer_query
    aggregates = Map.get(context, :aggregates, [])

    {:ok,
     %{
       data_layer_query
       | context: Map.put(context, :aggregates, [aggregate | aggregates]),
         aggregates: [aggregate | data_layer_query.aggregates]
     }}
  end

  @impl Ash.DataLayer
  @spec add_aggregates(t(), [Ash.Query.Aggregate.t()], Ash.Resource.t()) :: {:ok, t()}
  def add_aggregates(data_layer_query, aggregates, _resource) do
    %Query{context: context} = data_layer_query
    existing = Map.get(context, :aggregates, [])

    {:ok,
     %{
       data_layer_query
       | context: Map.put(context, :aggregates, aggregates ++ existing),
         aggregates: aggregates ++ data_layer_query.aggregates
     }}
  end

  @impl Ash.DataLayer
  @spec run_aggregate_query(t(), [Ash.Query.Aggregate.t()], Ash.Resource.t()) ::
          {:ok, map()} | {:error, term()}
  def run_aggregate_query(data_layer_query, aggregates, resource) do
    %Query{filters: filters, group_by: group_by} = data_layer_query

    # An aggregate reads a column, so that column has to be queryable —
    # otherwise the statement would need ALLOW FILTERING.
    case validate_aggregates(resource, aggregates) do
      {:error, reason} ->
        {:error, reason}

      :ok ->
        do_run_aggregate_query(filters, aggregates, resource, group_by)
    end
  end

  # The validator raises; the callback contract is `{:error, term()}`, so the
  # error is converted here rather than escaping the callback.
  defp validate_aggregates(resource, aggregates) do
    FilterValidator.validate_aggregate_filters(resource, aggregates)
    :ok
  rescue
    e in AshScylla.Error -> {:error, e}
  end

  defp do_run_aggregate_query(filters, aggregates, resource, group_by) do
    ctx = %{
      table: qualified_table(resource),
      filters: filters,
      resource: resource,
      repo: repo(resource),
      opts: build_opts(resource),
      group_by: group_by
    }

    case aggregate_where_clause(filters, resource) do
      {:error, {:unknown_filter, unknown}} ->
        unknown_filter_error!(unknown)

      {:ok, {where_clause, where_params}} ->
        ctx = Map.merge(ctx, %{where_clause: where_clause, where_params: where_params})

        case collect_aggregate_values(aggregates, ctx) do
          {:error, _reason} = error -> error
          map -> {:ok, map}
        end
    end
  end

  defp aggregate_where_clause(filters, _resource) when filters in [nil, []], do: {:ok, {"", []}}

  defp aggregate_where_clause(filters, resource) do
    uuid_fields = uuid_attribute_names(resource)
    cql_types = attr_cql_type_map(resource)
    QueryBuilder.build_where_clause(filters, uuid_fields, cql_types)
  end

  defp collect_aggregate_values(aggregates, ctx) do
    Enum.reduce_while(aggregates, %{}, fn aggregate, acc ->
      case run_single_aggregate(aggregate, ctx) do
        {:ok, value} -> {:cont, Map.put(acc, aggregate.name, value)}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp run_single_aggregate(aggregate, ctx) do
    case ctx.group_by do
      nil -> run_ungrouped_aggregate(aggregate, ctx)
      group_by -> run_grouped_aggregate(aggregate, ctx, group_by)
    end
  end

  defp run_ungrouped_aggregate(aggregate, ctx) do
    case build_aggregate_query(aggregate, ctx.table, ctx.where_clause, ctx.resource, ctx.filters) do
      {:error, reason} ->
        handle_result({:error, reason})

      {query, params} ->
        query_aggregate_value(ctx.repo, query, ctx.where_params ++ params, aggregate, ctx.opts)
    end
  end

  # A grouped aggregate read returns one result per group, each computed over
  # that group's rows.
  defp run_grouped_aggregate(aggregate, ctx, group_by) do
    {query, params} =
      build_grouped_aggregate_query(
        aggregate,
        ctx.table,
        ctx.where_clause,
        ctx.resource,
        group_by
      )

    query_grouped_aggregate_value(
      ctx.repo,
      query,
      ctx.where_params ++ params,
      aggregate,
      ctx.opts,
      group_by
    )
  end

  defp build_grouped_aggregate_query(aggregate, table, where_clause, resource, group_by) do
    group_columns = Enum.map_join(group_by, ", ", &QueryBuilder.cql_identifier/1)
    cql_field = Aggregates.aggregate_field_to_cql(aggregate, resource)

    query =
      IO.iodata_to_binary([
        "SELECT ",
        group_columns,
        ", ",
        cql_field,
        " FROM ",
        table,
        if(where_clause != "", do: [" WHERE ", where_clause], else: []),
        " GROUP BY ",
        group_columns
      ])

    {query, []}
  end

  defp query_grouped_aggregate_value(repo, query, params, aggregate, opts, group_by) do
    case repo.query(query, params, opts) do
      {:ok, %Xandra.Page{content: content}} when is_list(content) ->
        rows =
          Enum.map(content, fn row ->
            {group_values, [value]} = Enum.split(row, length(group_by))
            group = group_by |> Enum.zip(group_values) |> Map.new()

            Map.put(group, aggregate.name, value)
          end)

        {:ok, rows}

      {:error, error} ->
        handle_result({:error, error})
    end
  end

  defp query_aggregate_value(repo, query, params, aggregate, opts) do
    default_value = Map.get(aggregate, :default_value)

    case repo.query(query, params, opts) do
      {:ok, %Xandra.Page{content: [[value]]}} ->
        {:ok, value}

      {:ok, %Xandra.Page{content: content}} when content in [[], nil] ->
        {:ok, default_value}

      {:error, error} ->
        handle_result({:error, error})
    end
  end

  @impl Ash.DataLayer
  @spec add_calculation(t(), Ash.Query.Calculation.t(), Ash.Expr.t(), Ash.Resource.t()) ::
          {:ok, t()}
  def add_calculation(data_layer_query, calculation, expression, resource) do
    add_calculations(data_layer_query, [{calculation, expression}], resource)
  end

  @impl Ash.DataLayer
  @spec add_calculations(t(), [{Ash.Query.Calculation.t(), Ash.Expr.t()}], Ash.Resource.t()) ::
          {:ok, t()}
  def add_calculations(data_layer_query, calculations, resource) do
    # A calculation's expression may only reference attributes the resource
    # actually has — a typo in an expression would otherwise surface as an
    # obscure evaluation error.
    FilterValidator.validate_calculation_filters(
      resource,
      Enum.map(calculations, fn {calculation, expression} ->
        %{name: Map.get(calculation, :name), expression: expression}
      end)
    )

    %Query{context: context} = data_layer_query
    existing = Map.get(context, :calculations, [])

    {:ok,
     %{data_layer_query | context: Map.put(context, :calculations, existing ++ calculations)}}
  end

  @impl Ash.DataLayer
  @spec calculate(Ash.Resource.t(), list(Ash.Expr.t()), map()) ::
          {:ok, list(term())} | {:error, term()}
  def calculate(resource, expressions, context) do
    # CQL cannot evaluate an arbitrary Ash expression, so a calculation that
    # the data layer is asked for is evaluated in Elixir. The expression
    # arrives with its references already resolved to the record's values.
    expressions
    |> Enum.reduce_while({:ok, []}, fn expression, {:ok, results} ->
      case Ash.Expr.eval(expression, resource: resource, context: context) do
        {:ok, result} -> {:cont, {:ok, [result | results]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      {:error, error} -> {:error, error}
    end
  rescue
    # Evaluating an expression can raise (an unresolvable reference, for
    # instance). The callback contract is `{:ok, list} | {:error, term()}`,
    # so the failure is returned rather than raised.
    error -> {:error, error}
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  @spec build_aggregate_query(Ash.Query.Aggregate.t(), String.t(), String.t(), module(), list()) ::
          {String.t(), list()} | {:error, term()}
  defp build_aggregate_query(
         %{kind: :count, field: nil},
         table,
         where_clause,
         _resource,
         _filters
       ) do
    query =
      IO.iodata_to_binary([
        "SELECT COUNT(*) FROM ",
        table,
        if(where_clause != "", do: [" WHERE ", where_clause], else: [])
      ])

    {query, []}
  end

  defp build_aggregate_query(%{kind: :count} = aggregate, table, where_clause, resource, _filters) do
    field = Map.get(aggregate, :field)
    cql_field = resolve_aggregate_field(field, resource)

    query =
      IO.iodata_to_binary([
        "SELECT COUNT(",
        cql_field,
        ") FROM ",
        table,
        if(where_clause != "", do: [" WHERE ", where_clause], else: [])
      ])

    {query, []}
  end

  defp build_aggregate_query(%{kind: kind, field: field}, table, where_clause, resource, _filters)
       when kind in [:sum, :avg, :min, :max] do
    # CQL has no `SUM(*)`, `AVG(*)`, `MIN(*)` or `MAX(*)`: the aggregate has
    # to be computed over a concrete field. An aggregate that does not name
    # one is rejected rather than turned into a statement the server would
    # refuse — or, worse, into a different aggregate.
    cql_field = Aggregates.resolve_aggregate_field!(field, kind, resource)

    query =
      IO.iodata_to_binary([
        "SELECT ",
        String.upcase(to_string(kind)),
        "(",
        cql_field,
        ") FROM ",
        table,
        if(where_clause != "", do: [" WHERE ", where_clause], else: [])
      ])

    {query, []}
  end

  defp build_aggregate_query(%{kind: kind}, _table, _where_clause, _resource, _filters) do
    {:error,
     ScyllaError.from_error(
       "Aggregate kind #{kind} is not supported in ScyllaDB/Cassandra. Supported kinds: :count, :sum, :avg, :min, :max"
     )}
  end

  defp resolve_aggregate_field(nil, _resource), do: "*"

  defp resolve_aggregate_field(field, resource) when is_atom(field) do
    case Info.field(resource, field) do
      %{name: name} -> QueryBuilder.cql_identifier(name)
      nil -> QueryBuilder.cql_identifier(field)
    end
  end

  defp resolve_aggregate_field(%{name: name}, _resource) do
    QueryBuilder.cql_identifier(name)
  end

  defp resolve_aggregate_field(field, _resource) do
    QueryBuilder.cql_identifier(field)
  end

  # ============================================================================
  # Relationship Aggregate Support (aggregates do ... end)
  # ============================================================================

  # Attaches the aggregates of a read to the records it returned.
  #
  # The aggregates are computed with the grouped path (a single statement for
  # the whole read) unless the repository asks for the per-record path — see
  # `AshScylla.DataLayer.Aggregates` for the two paths and the switch between
  # them.
  @doc false
  def attach_aggregates(records, aggregates, resource, repo, opts) do
    Aggregates.attach(records, aggregates, resource, repo, opts)
  end

  @spec build_insert_statement(String.t(), map(), pos_integer() | nil, module()) ::
          {String.t(), list()}
  defp build_insert_statement(table, attrs, ttl, resource) do
    {sanitized_fields, values} = build_field_value_pairs(attrs, resource)
    query = insert_query(table, sanitized_fields, ttl)
    {query, values}
  end

  # Builds a parameterized INSERT statement shared by insert/upsert/bulk paths.
  defp insert_query(table, fields, ttl, suffix \\ []) do
    IO.iodata_to_binary([
      "INSERT INTO ",
      table,
      " (",
      Enum.join(fields, ", "),
      ") VALUES (",
      Enum.map_join(1..length(fields), ", ", fn _ -> "?" end),
      ")",
      suffix,
      if(ttl, do: [" USING TTL ", to_string(ttl)], else: [])
    ])
  end

  @spec normalize_bulk_options(keyword() | map()) :: keyword()
  defp normalize_bulk_options(opts) when is_map(opts) do
    Map.to_list(opts)
  end

  defp normalize_bulk_options(opts) when is_list(opts), do: opts

  @spec chunk_statements([{String.t(), list()}], pos_integer() | :infinity) :: [
          [{String.t(), list()}]
        ]
  defp chunk_statements(statements, :infinity), do: [statements]
  defp chunk_statements(statements, batch_size), do: Enum.chunk_every(statements, batch_size)

  @spec stream_bulk_records(Enumerable.t(Ash.Changeset.t()), module()) ::
          Enumerable.t(Ash.Resource.t())
  defp stream_bulk_records(changesets, resource) do
    Stream.map(changesets, fn changeset ->
      changeset
      |> changeset_to_insert_attrs(resource)
      |> to_ash_record(resource)
      # Ash matches bulk-created records back to their changesets through
      # `bulk_create_index` / `bulk_action_ref` metadata. Without it,
      # `Ash.Actions.Helpers.Bulk.lookup_changeset` cannot find the changeset
      # and the create fails with BadMapError whenever records are requested
      # (`return_records?: true`, or `notify?: true` — notifiers read the
      # record). Mirrors `Ash.DataLayer.Ets.bulk_create/3`.
      |> Bulk.put_metadata(changeset)
    end)
  end

  @spec do_upsert(map(), Ash.Changeset.t(), Ash.Resource.t(), module(), keyword()) ::
          {:ok, Ash.Resource.t()} | {:error, term()}
  defp do_upsert(attrs, changeset, resource, repo, opts) do
    query_opts = build_opts(resource, changeset.tenant, :create)
    ttl = Dsl.ttl(resource)
    lwt? = Dsl.lwt(resource)

    # The columns the upsert matches the row on.
    matched_fields = Keyword.get(opts, :fields) || Info.primary_key(resource)

    sanitized_table = qualified_table(resource, nil, changeset.tenant)

    {sanitized_fields, values} = build_field_value_pairs(attrs, resource)

    # Use INSERT ... IF NOT EXISTS for LWT upsert semantics
    lwt_suffix = if lwt?, do: " IF NOT EXISTS", else: ""

    query = insert_query(sanitized_table, sanitized_fields, ttl, lwt_suffix)

    Logger.debug(fn ->
      "AshScylla: Executing UPSERT matching on #{inspect(matched_fields)}: #{query} with params #{inspect(values)}"
    end)

    case repo.query(query, values, query_opts) do
      {:ok, %Xandra.Page{content: [[true]]}} ->
        {:ok, to_ash_record(attrs, resource)}

      {:ok, %Xandra.Page{content: [[false]]}} ->
        # LWT conflict — record already exists, do an update instead.
        pk_names =
          resource
          |> Info.attributes()
          |> Enum.filter(& &1.primary_key?)
          |> Enum.map(& &1.name)
          |> MapSet.new()

        update_attrs = Map.reject(attrs, fn {k, _} -> MapSet.member?(pk_names, k) end)
        do_update(update_attrs, changeset, resource, repo)

      {:ok, _} ->
        {:ok, to_ash_record(attrs, resource)}

      {:error, error} ->
        handle_result({:error, error})
    end
  end

  # Computes the calculations that were attached to the query and puts their
  # values on the records.
  #
  # Ash hands a data layer the calculations that are part of the query, and
  # expects the data layer to have computed them by the time the read
  # returns. CQL cannot evaluate an arbitrary Ash expression, so the
  # expression is evaluated in Elixir against each record.
  #
  # Three shapes are supported:
  #
  #   * `{calculation, expression}` — what `add_calculations/3` stores: the
  #     expression is evaluated against the record.
  #   * `%{module: module, opts: opts}` — a module-backed calculation, whose
  #     `calculate/2` is called with the record.
  #   * `%{expr: fun}` — a function that is called with the record.
  @spec apply_calculations([Ash.Resource.Record.t()], map(), module()) ::
          [Ash.Resource.Record.t()]
  defp apply_calculations(records, %{calculations: calculations}, resource)
       when is_list(calculations) do
    Enum.map(records, fn record ->
      Enum.reduce(calculations, record, fn calculation, acc ->
        case calculate_value(calculation, acc, resource) do
          {:ok, name, value} -> Map.put(acc, name, value)
          _ -> acc
        end
      end)
    end)
  end

  defp apply_calculations(records, _context, _resource), do: records

  # Computes one calculation's value for a record.
  @spec calculate_value(term(), Ash.Resource.Record.t(), module()) ::
          {:ok, atom(), term()} | {:error, term()}
  defp calculate_value({calculation, expression}, record, resource) do
    case evaluate_calculation(expression, record, resource) do
      {:ok, value} -> {:ok, Map.get(calculation, :name), value}
      error -> error
    end
  end

  defp calculate_value(%{module: module, opts: opts} = calculation, record, _resource)
       when is_atom(module) do
    if function_exported?(module, :calculate, 2) do
      {:ok, Map.get(calculation, :name), module.calculate([record], opts)}
    else
      {:error, :no_calculate_function}
    end
  end

  defp calculate_value(%{expr: expr} = calculation, record, _resource) when is_function(expr) do
    {:ok, Map.get(calculation, :name), expr.(record)}
  end

  defp calculate_value(_calculation, _record, _resource), do: {:error, :unsupported_calculation}

  # Evaluates a calculation's expression against a record.
  #
  # The expression's references are resolved from the record itself, which is
  # how Ash's own expression evaluation works.
  @spec evaluate_calculation(term(), Ash.Resource.t(), module()) ::
          {:ok, term()} | {:error, term()}
  defp evaluate_calculation(expression, record, resource) do
    Ash.Expr.eval(expression,
      record: record,
      resource: resource,
      context: %{}
    )
  rescue
    error -> {:error, error}
  end

  # ============================================================================
  # Helper Functions
  # ============================================================================

  @doc false
  @spec sanitize_identifier(String.t()) :: String.t() | no_return()
  defp sanitize_identifier(name) when is_binary(name) do
    Identifier.sanitize!(name)
  end

  @spec repo(module()) :: module()
  defp repo(resource) do
    Resolution.repo(resource)
  end

  @spec changeset_to_insert_attrs(term(), module()) :: map()
  defp changeset_to_insert_attrs(changeset, resource) do
    attrs = changeset.attributes

    # Add primary key if not present and autogenerate is configured
    attrs =
      Enum.reduce(Info.attributes(resource), attrs, fn attr, acc ->
        if attr.primary_key? && !Map.has_key?(acc, attr.name) && autogenerate_attribute?(attr) do
          Map.put(acc, attr.name, autogenerate_value(attr))
        else
          acc
        end
      end)

    attrs
  end

  @spec changeset_to_update_attrs(term(), module()) :: map()
  defp changeset_to_update_attrs(changeset, resource) do
    attrs = changeset.attributes

    if map_size(attrs) > 0 do
      Logger.debug(fn ->
        "AshScylla: changeset_to_update_attrs: using changeset.attributes with #{map_size(attrs)} keys: #{inspect(Map.keys(attrs))}"
      end)

      attrs
    else
      # For atomic updates, values are in :atomics, not :casted_attributes
      atomics = Map.get(changeset, :atomics, [])

      if is_list(atomics) and atomics != [] do
        # Extract simple values from atomics (skip expressions like `if ... do now() else ... end`)
        simple_atomics =
          atomics
          |> Enum.filter(fn
            {_key, value}
            when is_atom(value) or is_binary(value) or is_integer(value) or is_boolean(value) or
                   is_float(value) or is_nil(value) ->
              true

            {_key, _value} ->
              false
          end)
          |> Enum.into(%{})

        # Filter to only include actual resource attributes
        resource_attr_names =
          resource
          |> Info.attributes()
          |> Enum.flat_map(fn attr -> [attr.name, to_string(attr.name)] end)
          |> MapSet.new()

        filtered = Map.filter(simple_atomics, fn {k, _v} -> k in resource_attr_names end)

        Logger.debug(fn ->
          "AshScylla: changeset_to_update_attrs: using atomics with #{map_size(filtered)} keys: #{inspect(Map.keys(filtered))}"
        end)

        filtered
      else
        # Fallback to casted_attributes
        resource_attr_names =
          resource
          |> Info.attributes()
          |> Enum.flat_map(fn attr -> [attr.name, to_string(attr.name)] end)
          |> MapSet.new()

        casted = Map.get(changeset, :casted_attributes, %{})
        filtered = Map.filter(casted, fn {k, _v} -> k in resource_attr_names end)

        Logger.debug(fn ->
          "AshScylla: changeset_to_update_attrs: using casted_attributes with #{map_size(filtered)} keys: #{inspect(Map.keys(filtered))}"
        end)

        filtered
      end
    end
  end

  @spec autogenerate_value(map()) :: term()
  defp autogenerate_value(attr) do
    cond do
      attr.type && function_exported?(attr.type, :generator, 1) ->
        constraints = Map.get(attr, :constraints, [])
        attr.type.generator(constraints) |> Enum.at(0)

      attr.type in [UUID, :uuid, Ash.Type.UUID, :uuid_v7] ->
        generate_uuid()

      true ->
        nil
    end
  end

  @spec generate_uuid() :: String.t()
  defp generate_uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    "#{format_hex(a, 8)}-#{format_hex(b, 4)}-#{format_hex(c, 4)}-#{format_hex(d, 4)}-#{format_hex(e, 12)}"
  end

  defp format_hex(value, len) do
    value |> Integer.to_string(16) |> String.pad_leading(len, "0")
  end

  @spec autogenerate_attribute?(map()) :: boolean()
  defp autogenerate_attribute?(attr) do
    cond do
      Map.get(attr, :autogenerate?) == true ->
        true

      attr.type && function_exported?(attr.type, :autogenerate_enabled?, 0) &&
          attr.type.autogenerate_enabled?() ->
        true

      true ->
        is_function(Map.get(attr, :default))
    end
  end

  @spec do_insert(map(), module(), module(), term()) :: {:ok, term()} | {:error, term()}
  defp do_insert(attrs, resource, repo, tenant) do
    opts = build_opts(resource, tenant, :create)
    ttl = Dsl.ttl(resource)

    sanitized_table = qualified_table(resource, nil, tenant)
    {sanitized_fields, values} = build_field_value_pairs(attrs, resource)

    query = insert_query(sanitized_table, sanitized_fields, ttl)

    Logger.debug(fn ->
      "AshScylla: Executing INSERT on #{sanitized_table}: #{query} with #{inspect(values)}"
    end)

    with {:ok, _} <- repo.query(query, values, opts),
         pk <- get_primary_key(%{attributes: attrs}, resource),
         {:ok, record} <- fetch_by_primary_key(pk, resource, repo, tenant) do
      {:ok, to_ash_record(record, resource)}
    end
    |> handle_result()
  end

  # Records the tenant of a write in the row.
  #
  # A resource that declares the `:attribute` multitenancy strategy isolates
  # its rows by a column, so a write made under a tenant has to carry that
  # tenant in the column — otherwise the row would belong to no tenant at all,
  # and a read under any tenant would see it.
  @spec apply_tenant(map(), Ash.Changeset.t(), module()) :: map()
  defp apply_tenant(attrs, changeset, resource) do
    tenant = changeset.tenant
    attribute = multitenancy_attribute(resource)

    if tenant && attribute && effective_multitenancy_strategy(resource) == :attribute do
      Map.put(attrs, attribute, tenant)
    else
      attrs
    end
  end

  @spec do_update(map(), term(), module(), module()) :: {:ok, term()} | {:error, term()}
  defp do_update(attrs, changeset, resource, repo) do
    # If there are no changed attributes (e.g. only relationships touched),
    # skip the UPDATE entirely — generating UPDATE table SET WHERE ... is invalid CQL.
    if map_size(attrs) == 0 do
      Logger.debug(fn ->
        "do_update: no changed attributes, skipping UPDATE and fetching existing record"
      end)

      pk = get_primary_key(changeset, resource)

      case fetch_by_primary_key(pk, resource, repo, changeset.tenant) do
        {:ok, record} -> {:ok, to_ash_record(record, resource)}
        {:error, _} = error -> handle_result(error)
      end
    else
      do_update_non_empty(attrs, changeset, resource, repo)
    end
  end

  defp do_update_non_empty(attrs, changeset, resource, repo) do
    opts = build_opts(resource, changeset.tenant, :update)
    sanitized_table = qualified_table(resource, nil, changeset.tenant)

    {set_clauses, values} = build_set_clauses(attrs, resource)

    {filter_where, filter_values, filter_columns} = changeset_filter_where(changeset, resource)

    # The columns the filter constrains are taken out of the primary key
    # clause, so that a column is not constrained twice.
    {pk_where, pk_values} = build_pk_where_clause(changeset, resource, filter_columns)

    where =
      if filter_where == "",
        do: pk_where,
        else: "#{pk_where} AND #{filter_where}"

    # A write that carries a changeset filter is conditional: the statement
    # has to say whether the condition held, so that a write whose condition
    # no longer holds is rejected instead of applied. CQL's conditional form
    # (`IF EXISTS`) does that.
    conditional? = filter_where != ""

    # A write that carries a changeset filter is conditional: it must only be
    # applied when the condition still holds.
    #
    # The condition is part of the statement's WHERE clause, so the write
    # cannot touch a row that does not match it. A plain UPDATE says nothing
    # about whether it affected a row, so the row is checked first — a
    # conditional write is a "check and set", and a write whose condition no
    # longer holds has to be rejected rather than silently applied.
    if conditional? and
         not row_matches?(repo, resource, where, pk_values ++ filter_values) do
      {:error,
       StaleRecord.exception(
         resource: resource,
         filter: changeset.filter
       )}
    else
      lwt? = Dsl.lwt(resource)
      lwt_suffix = if lwt?, do: " IF EXISTS", else: ""

      # A write applies the time-to-live the resource declares, so an update
      # gives the row a fresh one.
      ttl = Dsl.ttl(resource)

      query =
        IO.iodata_to_binary([
          "UPDATE ",
          sanitized_table,
          if(ttl, do: [" USING TTL ", to_string(ttl)], else: []),
          " SET ",
          Enum.join(set_clauses, ", "),
          " WHERE ",
          where,
          lwt_suffix
        ])

      Logger.debug(fn -> "AshScylla: Executing UPDATE on #{sanitized_table}" end)

      case repo.query(query, values ++ pk_values ++ filter_values, opts) do
        {:ok, %Xandra.Page{content: [[false]]}} ->
          # LWT: record didn't exist, or no longer matched the filter
          {:error,
           StaleRecord.exception(
             resource: resource,
             filter: changeset.filter
           )}

        {:ok, _} ->
          case fetch_by_pk(changeset, resource, repo) do
            {:ok, record} -> {:ok, to_ash_record(record, resource)}
            {:error, _} = error -> handle_result(error)
          end

        {:error, error} ->
          handle_result({:error, error})
      end
    end
  end

  # Whether a row matches the given WHERE clause.
  #
  # Used to check a conditional write's condition before it is applied: CQL
  # says nothing about whether an UPDATE or a DELETE affected a row, so the
  # row has to be looked up.
  @spec row_matches?(module(), module(), String.t(), list()) :: boolean()
  defp row_matches?(repo, resource, where, params) do
    # CQL has no `SELECT <literal>` form — a select list is either `*` or a
    # list of columns — so the row's presence is probed with `SELECT *` and
    # the `LIMIT 1` short-circuits the rest of the partition.
    query =
      IO.iodata_to_binary([
        "SELECT * FROM ",
        qualified_table(resource),
        " WHERE ",
        where,
        " LIMIT 1"
      ])

    case repo.query(query, params, build_opts(resource)) do
      {:ok, %Xandra.Page{content: content}} -> content != []
      _ -> false
    end
  end

  @spec do_delete(term(), module(), module()) :: :ok | {:error, term()}
  defp do_delete(changeset, resource, repo) do
    opts = build_opts(resource, changeset.tenant, :destroy)
    sanitized_table = qualified_table(resource, nil, changeset.tenant)

    filters = changeset.filter |> List.wrap()
    {filter_where, filter_values, filter_columns} = changeset_filter_where(changeset, resource)
    needs_allow_filtering = needs_allow_filtering?(resource, filters)

    {pk_where, pk_values} = build_pk_where_clause(changeset, resource, filter_columns)

    where =
      if filter_where == "",
        do: pk_where,
        else: "#{pk_where} AND #{filter_where}"

    conditional? = filter_where != ""

    # A conditional delete is a "check and delete": the row is only removed
    # when the condition still holds. CQL says nothing about whether a DELETE
    # affected a row, so the row is checked first.
    if conditional? and
         not row_matches?(repo, resource, where, pk_values ++ filter_values) do
      {:error,
       StaleRecord.exception(
         resource: resource,
         filter: changeset.filter
       )}
    else
      lwt? = Dsl.lwt(resource)
      lwt_suffix = if lwt?, do: " IF EXISTS", else: ""

      query =
        IO.iodata_to_binary([
          "DELETE FROM ",
          sanitized_table,
          " WHERE ",
          where,
          if(needs_allow_filtering, do: " ALLOW FILTERING", else: ""),
          lwt_suffix
        ])

      Logger.debug(fn -> "AshScylla: Executing DELETE on #{sanitized_table}" end)

      case repo.query(query, pk_values ++ filter_values, opts) do
        {:ok, %Xandra.Page{content: [[true]]}} ->
          # LWT: record existed and was deleted
          :ok

        {:ok, %Xandra.Page{content: [[false]]}} ->
          # LWT: record didn't exist, or no longer matched the filter
          {:error,
           StaleRecord.exception(
             resource: resource,
             filter: changeset.filter
           )}

        {:ok, _} ->
          :ok

        {:error, error} ->
          handle_result({:error, error})
      end
    end
  end

  # Renders the changeset filter into a WHERE clause.
  #
  # A changeset filter is the condition a write is conditional on — the
  # `optimistic_lock` change, or a filter-based policy. It has to be part of
  # the statement: without it the write is applied to the row whether or not
  # the condition still holds, which is exactly what an optimistic lock is
  # supposed to prevent.
  #
  # CQL constrains what a write can be conditional on: the WHERE clause of an
  # UPDATE or a DELETE may only name the primary key columns. A condition on
  # any other column cannot be expressed at all, so it is rejected here rather
  # than silently ignored.
  #
  # The columns the filter names are taken out of the primary key clause, so
  # that a column is not constrained twice.
  @spec changeset_filter_where(term(), module()) :: {String.t(), list(), [atom()]}
  defp changeset_filter_where(changeset, resource) do
    case Map.get(changeset, :filter) do
      nil ->
        {"", [], []}

      [] ->
        {"", [], []}

      filter ->
        # A changeset's filter is a single expression, but a list of them is
        # accepted too.
        filters = List.wrap(filter)

        FilterValidator.validate_write_filter(resource, filters)

        uuid_fields = uuid_attribute_names(resource)
        cql_types = attr_cql_type_map(resource)

        {clauses, params, columns} =
          Enum.reduce(filters, {[], [], []}, fn filter, {clauses, params, columns} ->
            {column, value} = equality_condition!(filter, resource)

            {clause, param} =
              build_set_or_where_clause(column, value, uuid_fields, cql_types, resource)

            {clauses ++ [clause], params ++ [param], columns ++ [column]}
          end)

        {Enum.join(clauses, " AND "), params, Enum.uniq(columns)}
    end
  end

  # Extracts the column and the value of an equality condition.
  #
  # CQL's conditional form tests a column for equality, so anything else
  # cannot be expressed.
  @spec equality_condition!(
          %{left: map(), right: binary() | number() | %{value: term()}},
          module()
        ) :: {atom(), term()}
  defp equality_condition!(%{left: left, right: right} = filter, resource) do
    unless match?(%{operator: :eq}, filter) or match?(%{op: :eq}, filter) do
      raise AshScylla.Error,
        message:
          "A write can only be conditional on an equality condition, but the changeset " <>
            "filter uses #{inspect(Map.get(filter, :operator) || Map.get(filter, :op))}."
    end

    {condition_column(left), condition_value(right, resource)}
  end

  defp equality_condition!(filter, _resource) do
    raise AshScylla.Error,
      message:
        "A write's changeset filter has to be an equality condition, but it is " <>
          "#{inspect(filter)}."
  end

  # The column a condition applies to.
  @spec condition_column(term()) :: atom()
  defp condition_column(%Ash.Query.Ref{attribute: %{name: name}}), do: name
  defp condition_column(%Ash.Query.Ref{attribute: name}) when is_atom(name), do: name
  defp condition_column(%{name: name}) when is_atom(name), do: name
  defp condition_column(%{left: %{name: name}}) when is_atom(name), do: name

  defp condition_column(other) do
    raise AshScylla.Error,
      message: "A write's changeset filter has to name a column, but it is #{inspect(other)}."
  end

  # The value a condition compares against.
  @spec condition_value(binary() | number() | %{value: term()}, module()) :: term()
  defp condition_value(%{value: value}, _resource), do: value

  defp condition_value(value, _resource) when is_binary(value) or is_number(value), do: value

  defp condition_value(other, _resource) do
    raise AshScylla.Error,
      message:
        "A write's changeset filter has to compare against a literal value, but it is " <>
          "#{inspect(other)}."
  end

  @spec fetch_by_primary_key(map(), module(), module(), term()) ::
          {:ok, term()} | {:error, term()}
  defp fetch_by_primary_key(pk, resource, repo, tenant) do
    sanitized_table = qualified_table(resource, nil, tenant)
    {pk_where, pk_values} = build_where_from_map(pk, resource)

    query =
      IO.iodata_to_binary([
        "SELECT * FROM ",
        sanitized_table,
        " WHERE ",
        pk_where,
        " LIMIT 1"
      ])

    Logger.debug(fn ->
      "AshScylla: Executing SELECT: #{query} with params #{inspect(pk_values)}"
    end)

    case repo.query(query, pk_values, build_opts(resource, tenant)) do
      {:ok, %Xandra.Page{content: [row | _], columns: columns}} when columns != nil ->
        {:ok, {row, columns}}

      {:ok, %Xandra.Page{content: [row | _]}} ->
        {:ok, row}

      {:ok, %Xandra.Page{content: []}} ->
        not_found_error(sanitized_table, pk)

      {:ok, %Xandra.Page{content: nil}} ->
        not_found_error(sanitized_table, pk)

      # Handle plain maps (used by FakeRepo in tests)
      {:ok, %{content: [row | _], columns: columns}} when columns != nil ->
        {:ok, {row, columns}}

      {:ok, %{content: [row | _]}} ->
        {:ok, row}

      {:ok, %{content: []}} ->
        not_found_error(sanitized_table, pk)

      {:ok, %{content: nil}} ->
        not_found_error(sanitized_table, pk)

      {:error, error} ->
        handle_result({:error, error})
    end
  end

  defp not_found_error(table, pk) do
    {:error,
     ScyllaError.from_error("Record not found in table #{table} with primary key #{inspect(pk)}")}
  end

  defp fetch_by_pk(changeset, resource, repo) do
    # The primary key is taken from the changeset's attributes *and* from the
    # record it was built from: an update's changeset only carries the
    # attributes that changed, so the primary key is usually in the record
    # rather than in the changeset.
    pk = get_primary_key_from_changeset(changeset, resource)
    fetch_by_primary_key(pk, resource, repo, changeset.tenant)
  end

  @spec get_primary_key(term(), module()) :: map()
  defp get_primary_key(changeset, resource) do
    Enum.reduce(Info.attributes(resource), %{}, fn attr, acc ->
      if attr.primary_key? do
        Map.put(acc, attr.name, Map.get(changeset.attributes, attr.name))
      else
        acc
      end
    end)
  end

  @spec get_primary_key_from_changeset(map(), module()) :: map()
  defp get_primary_key_from_changeset(changeset, resource) do
    pk_from_attrs = get_primary_key(changeset, resource)

    pk_from_data =
      case Map.get(changeset, :data) do
        data when is_map(data) ->
          data_attributes = Map.get(data, :attributes, %{})
          pk_from_struct = primary_key_values_from_map(data, resource)

          if map_size(data_attributes) > 0 and map_size(pk_from_struct) == 0 do
            primary_key_values_from_map(data_attributes, resource)
          else
            pk_from_struct
          end

        _ ->
          %{}
      end

    # Merge: prefer non-nil attributes, fall back to data values
    pk_from_attrs_non_nil = Map.reject(pk_from_attrs, fn {_k, v} -> is_nil(v) end)
    Map.merge(pk_from_data, pk_from_attrs_non_nil)
  end

  # Collects non-nil primary key values from a data map (struct or plain map).
  @spec primary_key_values_from_map(map(), module()) :: map()
  defp primary_key_values_from_map(data, resource) do
    Enum.reduce(Info.attributes(resource), %{}, fn attr, acc ->
      if attr.primary_key? do
        case Map.get(data, attr.name) do
          nil -> acc
          val -> Map.put(acc, attr.name, val)
        end
      else
        acc
      end
    end)
  end

  # Extract column names once per page. Xandra columns can be 4-tuples:
  # {keyspace, table, column_name, type}, 3-tuples: {keyspace, table, column_name}
  # (some Xandra versions), or plain strings (some test fakes).
  @spec column_names(list()) :: [String.t()]
  defp column_names(columns) when is_list(columns) do
    Enum.map(columns, fn
      {_, _, name, _} when is_binary(name) -> name
      {_, _, name} when is_binary(name) -> name
      name when is_binary(name) -> name
    end)
  end

  @spec to_ash_record(term(), module(), list() | nil) :: struct()
  defp to_ash_record(record, resource, columns \\ nil)

  defp to_ash_record({row, columns}, resource, _) do
    to_ash_record(row, resource, columns)
  end

  defp to_ash_record(record, resource, names) when is_list(record) and is_list(names) do
    # Convert positional list from Xandra to a map using precomputed column names.
    # Column entries may be plain names (strings) or Xandra column tuples
    # ({keyspace, table, name[, type]}) — extract the name in both cases.
    record_map =
      record
      |> Enum.zip(names)
      |> Enum.reduce(%{}, fn {value, col}, acc ->
        col_name =
          case col do
            {_, _, name, _} when is_binary(name) -> name
            {_, _, name} when is_binary(name) -> name
            name when is_binary(name) -> name
            other -> other
          end

        Map.put(acc, col_name, value)
      end)

    to_ash_record(record_map, resource)
  end

  defp to_ash_record(record, resource, _columns) when is_list(record) do
    # Fallback: use attribute order (may not match column order from Scylla)
    attr_names = resource |> Info.attributes() |> Enum.map(& &1.name)

    record_map =
      record
      |> Enum.zip(attr_names)
      |> Enum.reduce(%{}, fn {value, key}, acc -> Map.put(acc, key, value) end)

    to_ash_record(record_map, resource)
  end

  defp to_ash_record(record, resource, _columns) when is_tuple(record) do
    record |> Tuple.to_list() |> to_ash_record(resource)
  end

  defp to_ash_record(record, resource, _columns) when is_map(record) do
    uuid_fields = uuid_attribute_names(resource)
    atom_fields = atom_attribute_names(resource)

    attrs =
      resource
      |> Info.attributes()
      |> Enum.reduce(%{}, fn attr, acc ->
        value =
          case Map.fetch(record, attr.name) do
            {:ok, v} -> v
            :error -> Map.get(record, to_string(attr.name))
          end

        decoded_value =
          cond do
            attr.name in uuid_fields and is_binary(value) and byte_size(value) == 16 ->
              case Types.uuid_binary_to_string(value) do
                {:ok, str} -> str
                _ -> value
              end

            attr.name in atom_fields and is_binary(value) ->
              String.to_atom(value)

            true ->
              value
          end

        Map.put(acc, attr.name, decoded_value)
      end)

    struct(resource, attrs)
  end

  # Public test helper that exercises the private `to_ash_record/3` map branch.
  @doc false
  def to_ash_record_public(record, resource), do: to_ash_record(record, resource, nil)

  @doc false
  def build_query_opts_public(resource, data_layer_query) do
    build_query_opts(resource, data_layer_query)
  end

  # Public test helper that exercises the in-memory sort fallback.
  @doc false
  def maybe_apply_in_memory_sort_public(records, sorts, dropped?) do
    maybe_apply_in_memory_sort(records, sorts, dropped?)
  end

  # Build repo query options from resource configuration (consistency only).
  # Keyspace is handled at connection level; TTL is inline in CQL.
  @spec build_opts(module(), term()) :: keyword()
  defp build_opts(resource, tenant \\ nil, action_type \\ nil) do
    keyspace = resource_keyspace(resource, tenant)

    []
    |> maybe_put(:consistency, consistency_for(resource, action_type))
    |> maybe_put(:keyspace, sanitize_keyspace(keyspace))
    |> maybe_put(:timeout, @default_query_timeout)
    |> merge_repo_settings(repo_for(resource))
  end

  # The consistency level a statement uses.
  #
  # A resource may declare a consistency level per action; the statement an
  # action issues uses the level declared for that action, and the resource's
  # own consistency level otherwise.
  @spec consistency_for(module(), atom() | nil) :: atom() | nil
  defp consistency_for(resource, action_type) do
    per_action = Dsl.per_action_consistency(resource) || %{}

    case action_type && Map.get(per_action, action_type) do
      nil -> Dsl.consistency(resource)
      level -> level
    end
  end

  # Build query options for read operations.
  #
  # The options are produced by `AshScylla.DataLayer.QueryOptimizer`, which
  # sizes the page according to the query (a point lookup wants a small page,
  # a full scan a large one) and applies the speculative-retry and serial
  # consistency settings the repository configures.
  #
  # Keyspace is handled at connection level.
  @spec build_query_opts(module(), t()) :: keyword()
  defp build_query_opts(resource, data_layer_query) do
    keyspace = resource_keyspace(resource, data_layer_query.tenant)
    repo = repo_for(resource)

    optimizer_opts =
      [
        consistency: consistency_for(resource, action_type(data_layer_query.context)),
        timeout: @default_query_timeout,
        page_size: QueryOptimizer.optimal_page_size(data_layer_query)
      ]
      |> merge_repo_settings(repo)

    # A repository may configure the page size itself, which replaces the size
    # the optimizer would pick for the query.
    optimizer_opts =
      case repo_config(repo)[:page_size] do
        nil -> optimizer_opts
        page_size -> Keyword.put(optimizer_opts, :page_size, page_size)
      end

    QueryOptimizer.optimize(data_layer_query, optimizer_opts)
    |> maybe_put(:keyspace, sanitize_keyspace(keyspace))
  end

  # Merges the execution settings a repository may configure into the
  # optimizer's options.
  #
  #   config :my_app, MyApp.Repo,
  #     nodes: [...],
  #     keyspace: "my_app",
  #     speculative_retry: :"99percentile",
  #     speculative_retry_delay_ms: 500,
  #     serial_consistency: :serial,
  #     timeout: 10_000
  #
  # A `:timeout` configured on the repository replaces the timeout the data
  # layer would otherwise use.
  defp merge_repo_settings(opts, repo) do
    config = repo_config(repo)

    opts
    |> maybe_put(:speculative_retry, config[:speculative_retry])
    |> maybe_put(:speculative_retry_delay_ms, config[:speculative_retry_delay_ms])
    |> maybe_put(:serial_consistency, config[:serial_consistency])
    |> maybe_put(:timeout, config[:timeout])
  end

  # The type of the action a query belongs to — `:read`, `:create`,
  # `:update` or `:destroy`.
  @spec action_type(map() | nil) :: atom() | nil
  defp action_type(context) when is_map(context) do
    case Map.get(context, :action) do
      %{type: type} -> type
      _other -> nil
    end
  end

  defp action_type(_context), do: nil

  defp repo_config(repo) do
    if function_exported?(repo, :config, 0) do
      repo.config() || []
    else
      []
    end
  rescue
    _ -> []
  end

  defp repo_for(resource) do
    repo(resource)
  rescue
    _ -> nil
  end

  @spec sanitize_keyspace(String.t() | nil) :: String.t() | nil
  defp sanitize_keyspace(nil), do: nil
  defp sanitize_keyspace(keyspace), do: sanitize_identifier(keyspace)

  # Resolves the effective keyspace for a resource: the resource-level `scylla`
  # DSL setting wins, otherwise the keyspace configured on the resource's repo
  # (e.g. `config :my_app, MyApp.Repo, keyspace: ...`) is used. This mirrors the
  # resolution in `AshScylla.resource_keyspace/2`.
  #
  # A resource that declares that its tenants are separated by keyspace issues
  # its statements against the keyspace that belongs to the request's tenant.
  @spec resource_keyspace(module(), term()) :: String.t() | nil
  defp resource_keyspace(resource, tenant) do
    case tenant_keyspace(resource, tenant) do
      nil -> Resolution.keyspace(resource)
      keyspace -> keyspace
    end
  end

  # The keyspace that belongs to a tenant, when the resource declares that its
  # tenants are separated by keyspace.
  @spec tenant_keyspace(module(), term()) :: String.t() | nil
  defp tenant_keyspace(resource, tenant) do
    with true <- not is_nil(tenant),
         %{strategy: :keyspace} = multitenancy <- Dsl.multitenancy(resource) do
      prefix = Map.get(multitenancy, :keyspace_prefix) || ""
      sanitize_keyspace("#{prefix}#{tenant}")
    else
      _other -> nil
    end
  end

  @doc """
  Returns the qualified table name (with keyspace prefix if configured).

  ## Examples

      iex> AshScylla.DataLayer.qualified_table(MyResource)
      "test_ks.my_table"

  """
  @spec qualified_table(module()) :: String.t()
  def qualified_table(resource) do
    qualified_table(resource, nil)
  end

  @doc """
  Returns the qualified table name (with keyspace prefix if configured) of a
  resource, derived in the context of a domain.

  The domain is what the table name is derived from when the resource
  declares none, so two resources with the same name in different domains
  resolve to different tables.

  ## Examples

      iex> AshScylla.DataLayer.qualified_table(MyResource)
      "test_ks.my_table"

  """
  @spec qualified_table(module(), module() | nil) :: String.t()
  def qualified_table(resource, domain) do
    qualified_table(resource, domain, nil)
  end

  @doc """
  Returns the qualified table name of a resource, for a request made under a
  tenant.

  A resource that declares that its tenants are separated by keyspace issues
  its statements against the keyspace that belongs to the request's tenant.
  """
  @spec qualified_table(module(), module() | nil, term()) :: String.t()
  def qualified_table(resource, domain, tenant) do
    # Use the same quoting rule as `source/1` (QueryBuilder.cql_identifier/1):
    # quote only CQL reserved words, leaving ordinary identifiers bare. This
    # keeps `qualified_table/3` consistent with the table name used in reads
    # while still producing valid CQL for reserved-word table names such as
    # "order".
    domain = domain || Info.domain(resource)
    table = Resolution.table_name(resource, domain)

    case resource_keyspace(resource, tenant) do
      nil -> table
      ks -> "#{sanitize_keyspace(ks)}.#{table}"
    end
  end

  @spec maybe_put(
          keyword(),
          :consistency
          | :keyspace
          | :serial_consistency
          | :speculative_retry
          | :speculative_retry_delay_ms
          | :timeout,
          term()
        ) :: keyword()
  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  # Raises the standard error used when a filter expression cannot be translated to CQL.
  # Centralizes the identical message produced in several query paths.
  @spec unknown_filter_error!(term()) :: no_return()
  defp unknown_filter_error!(unknown) do
    raise AshScylla.Error,
      message:
        "AshScylla: Unable to translate filter expression to CQL: " <>
          "#{inspect(unknown)}. The query was not executed to avoid returning " <>
          "a broader result set than intended."
  end

  # Normalize ScyllaDB/Xandra errors into AshScylla errors.
  @spec handle_result({:ok, term()} | :ok | {:error, term()}) ::
          {:ok, term()} | :ok | {:error, ScyllaError.t()}
  defp handle_result({:ok, _} = ok), do: ok
  defp handle_result(:ok), do: :ok
  defp handle_result({:error, %ScyllaError{}} = error), do: error

  defp handle_result({:error, %Xandra.Error{} = error}) do
    {:error, AshScylla.Error.wrap_xandra_error(error)}
  end

  defp handle_result({:error, %Xandra.ConnectionError{} = error}) do
    {:error, AshScylla.Error.wrap_xandra_error(error)}
  end

  defp handle_result({:error, error}) do
    Logger.error("AshScylla: Unexpected data layer error: #{inspect(error)}")
    {:error, AshScylla.Error.wrap_xandra_error(error)}
  end

  # Determines if a query needs ALLOW FILTERING for secondary index scans.
  # Used by destroy_query/4 and do_delete/3 to avoid duplication.
  @spec needs_allow_filtering?(module(), list()) :: boolean()
  defp needs_allow_filtering?(resource, filters) do
    pk_columns =
      if Info.resource?(resource) do
        resource
        |> Info.primary_key()
        |> MapSet.new()
      else
        MapSet.new()
      end

    secondary_indexed_columns =
      resource
      |> Dsl.secondary_indexes()
      |> Enum.flat_map(fn idx -> idx.columns end)
      |> MapSet.new()

    filter_columns = QueryBuilder.get_filter_columns(filters)

    filter_columns != [] and
      Enum.any?(filter_columns, fn col -> MapSet.member?(secondary_indexed_columns, col) end) and
      Enum.all?(filter_columns, fn col ->
        MapSet.member?(pk_columns, col) or MapSet.member?(secondary_indexed_columns, col)
      end)
  end

  # Builds the WHERE clause result for update_query and destroy_query.
  # Returns {:ok, {clause, params}} or {:error, {:unknown_filter, term()}}.
  @spec build_where_result(t(), Ash.Changeset.t(), module()) ::
          {:ok, {String.t(), [term()]}} | {:error, {:unknown_filter, term()}}
  defp build_where_result(data_layer_query, changeset, resource) do
    %Query{filters: filters} = data_layer_query

    case filters do
      [] ->
        {clause, params} = build_pk_where_clause(changeset, resource)
        {:ok, {clause, params}}

      _ ->
        uuid_fields = uuid_attribute_names(resource)
        cql_types = attr_cql_type_map(resource)
        QueryBuilder.build_where_clause(filters, uuid_fields, cql_types)
    end
  end

  # ---------------------------------------------------------------------------
  # SQL Construction Helpers
  # ---------------------------------------------------------------------------

  @spec build_field_value_pairs(map(), module()) :: {[String.t()], [term()]}
  defp build_field_value_pairs(attrs, resource) do
    uuid_fields = uuid_attribute_names(resource)
    cql_types = attr_cql_type_map(resource)

    {fields, values} =
      Enum.reduce(attrs, {[], []}, fn {k, v}, {fs, vs} ->
        value =
          if uuid_field?(k, v, uuid_fields, resource) do
            case Types.uuid_string_to_binary(v) do
              {:ok, bin} -> bin
              _ -> v
            end
          else
            v
          end

        wrapped = wrap_typed(value, k, cql_types)
        {[QueryBuilder.cql_identifier(to_string(k)) | fs], [wrapped | vs]}
      end)

    {Enum.reverse(fields), :lists.reverse(values)}
  end

  @spec build_set_clauses(map(), module()) :: {[String.t()], [term()]}
  defp build_set_clauses(attrs, resource) do
    build_clause_pairs(attrs, resource)
  end

  @spec build_where_from_map(map(), module()) :: {String.t(), [term()]}
  defp build_where_from_map(pk_map, resource) do
    {clauses, values} = build_clause_pairs(pk_map, resource)
    {Enum.join(clauses, " AND "), values}
  end

  # Builds quoted "col = ?" clause pairs (and their wrapped values) from a
  # key-value map, shared by SET and WHERE clause construction.
  @spec build_clause_pairs(map(), module()) :: {[String.t()], [term()]}
  defp build_clause_pairs(kv_map, resource) do
    uuid_fields = uuid_attribute_names(resource)
    cql_types = attr_cql_type_map(resource)

    kv_map
    |> Enum.map(fn {k, v} ->
      build_set_or_where_clause(k, v, uuid_fields, cql_types, resource)
    end)
    |> Enum.unzip()
  end

  @spec build_pk_where_clause(map(), module(), [atom()]) :: {String.t(), [term()]}
  defp build_pk_where_clause(changeset, resource, exclude_columns \\ []) do
    pk =
      changeset
      |> get_primary_key_from_changeset(resource)
      |> Map.reject(fn {key, _value} -> key in exclude_columns end)

    build_where_from_map(pk, resource)
  end

  # Shared helper for building SET or WHERE clauses from key-value pairs.
  # Returns {clause_string, wrapped_value}.
  defp build_set_or_where_clause(key, value, uuid_fields, cql_types, resource) do
    sanitized = QueryBuilder.cql_identifier(to_string(key))

    processed_value =
      if uuid_field?(key, value, uuid_fields, resource) do
        case Types.uuid_string_to_binary(value) do
          {:ok, bin} -> bin
          _ -> value
        end
      else
        value
      end

    wrapped = wrap_typed(processed_value, key, cql_types)
    {"#{sanitized} = ?", wrapped}
  end

  # Returns a MapSet of attribute names (atoms and strings) declared as UUID.
  # Used by the read path to decide which filter string values should be
  # encoded as 16-byte UUID binaries.
  @spec uuid_attribute_names(module()) :: MapSet.t(atom() | String.t())
  def uuid_attribute_names(resource) do
    if Info.resource?(resource) do
      resource
      |> Info.attributes()
      |> Enum.filter(fn attr ->
        # Detect any UUID-family attribute. We resolve the attribute's declared
        # type to its short name and check whether it contains "uuid". This
        # catches :uuid, :uuid_v7 (used by uuid_v7_primary_key), Ash.Type.UUID,
        # and any custom UUID type module (e.g. MyApp.UUIDv7, whose module name
        # or storage_type resolves to a uuid-like name). Previously only
        # Ash.Type.UUID and :uuid were recognized, so attributes declared as
        # :uuid_v7 were missed and their 36-char string values were bound as
        # text, causing "Validation failed for uuid - got 36 bytes".
        #
        # NOTE: we intentionally do NOT use resolve_attr_cql_type/1 here, because
        # that maps unknown UUID variants (e.g. :uuid_v7) to "text", which would
        # defeat detection.
        type = attr.type
        short = resolve_type_name(type)
        # Check both the resolved short name and the raw type's string form so
        # custom UUID modules (e.g. MyApp.UUIDv7) are also detected. Tuple types
        # (e.g. {:array, :string}) can't be stringified directly, so guard the
        # conversion.
        type_str = if is_atom(short), do: Atom.to_string(short), else: inspect(short)
        raw_str = if is_atom(type), do: Atom.to_string(type), else: inspect(type)

        (is_atom(short) and (type_str =~ "uuid" or raw_str =~ "uuid")) or
          (is_binary(short) and short =~ "uuid")
      end)
      |> Enum.flat_map(fn attr -> [attr.name, to_string(attr.name)] end)
      |> MapSet.new()
    else
      %MapSet{}
    end
  end

  # Resolves an Ash attribute type to its short name atom (e.g. :uuid_v7,
  # :uuid, :string). Module types are resolved via storage_type/1 or the Ash
  # type registry; plain atoms pass through.
  @doc false
  @spec resolve_type_name(atom() | tuple()) :: atom() | tuple()
  defp resolve_type_name(type) when is_atom(type) do
    cond do
      # Already a plain atom (e.g. :uuid, :uuid_v7, :string) — pass through
      not match?("Elixir." <> _, Atom.to_string(type)) ->
        type

      # Ash type module with storage_type/1 (e.g. Ash.Type.UUID -> :uuid)
      function_exported?(type, :storage_type, 1) ->
        case type.storage_type([]) do
          storage_type when is_atom(storage_type) -> storage_type
          _ -> type
        end

      # Fallback: try to find in Ash.Type.Registry by module
      true ->
        case Ash.Type.Registry.short_names() |> List.keyfind(type, 1) do
          {short_name, _module} -> short_name
          nil -> type
        end
    end
  end

  # Collection types arrive as {:array, inner_type}; resolve the inner type.
  defp resolve_type_name({:array, inner_type}) when is_atom(inner_type) do
    {:array, resolve_type_name(inner_type)}
  end

  defp resolve_type_name(other), do: other

  # Returns a MapSet of attribute names (atoms) that are typed as Atom.
  # These attributes need string-to-atom conversion when read from ScyllaDB.
  @spec atom_attribute_names(module()) :: MapSet.t(atom())
  defp atom_attribute_names(resource) do
    resource
    |> Info.attributes()
    |> Enum.filter(fn attr ->
      case attr.type do
        Ash.Type.Atom -> true
        :atom -> true
        _ -> false
      end
    end)
    |> Enum.map(& &1.name)
    |> MapSet.new()
  end

  # Returns true if the value should be converted from a UUID string to binary.
  # Conversion is gated strictly on the *attribute's declared type*: only
  # attributes configured as UUID (by name) are eligible. We deliberately do
  # NOT fall back to a value-based heuristic (36-char string with 4 hyphens)
  # because ordinary text values can match that shape by coincidence and would
  # be silently corrupted into a 16-byte binary.
  @spec uuid_field?(term(), term(), MapSet.t(), module()) :: boolean()
  defp uuid_field?(k, v, uuid_fields, _resource) do
    is_binary(v) and k in uuid_fields
  end

  # Builds a map of attribute name (atom & string) => CQL type string for typed params.
  # This allows the data layer to correctly tag FLOAT vs DOUBLE values for Xandra.
  @doc false
  @spec attr_cql_type_map(module()) :: %{(atom() | String.t()) => String.t()}
  def attr_cql_type_map(resource) do
    if Info.resource?(resource) do
      resource
      |> Info.attributes()
      |> Enum.reduce(%{}, fn attr, acc ->
        cql = resolve_attr_cql_type(attr)

        acc
        |> Map.put(attr.name, cql)
        |> Map.put(to_string(attr.name), cql)
      end)
    else
      %{}
    end
  end

  # Resolves the CQL type for an Ash attribute, trying storage_type/1 first
  # for Ash type modules, then falling back to the raw attr.type.
  defp resolve_attr_cql_type(attr) do
    if is_atom(attr.type) and function_exported?(attr.type, :storage_type, 1) do
      Types.ash_type_to_cql(attr.type.storage_type([]))
    else
      Types.ash_type_to_cql(attr.type)
    end
  end

  # ---------------------------------------------------------------------------
  # Ash → CQL Type Mapping
  # ---------------------------------------------------------------------------

  # Maps an Ash attribute type to a Xandra-compatible CQL type string.
  # Xandra's TypeParser.parse/1 parses these strings into the internal
  # representation used by encode_value/2 (e.g., "list<text>" → {:list, [:text]}).
  #
  # The mapping itself lives in `AshScylla.DataLayer.Types`, which is the
  # single source of truth for it — the same mapping is used to generate DDL
  # and to type the values bound to a statement.
  @spec ash_type_to_cql(atom() | tuple()) :: String.t()
  @deprecated "Use AshScylla.DataLayer.Types.ash_type_to_cql/1 instead"
  def ash_type_to_cql(type), do: Types.ash_type_to_cql(type)

  # ---------------------------------------------------------------------------
  # Value Type Wrapping
  # ---------------------------------------------------------------------------

  # Wraps values into {cql_type_string, value} tuples for Xandra 0.19.x.
  # Xandra requires typed parameters for simple queries — raw Elixir values
  # are not accepted. This function produces the correct type tag for every
  # Elixir value type, falling back to runtime type inference when the
  # attribute's declared CQL type is unavailable or incompatible.
  #
  # The cql_types map (from attr_cql_type_map/1) provides the declared CQL
  # type for each attribute. When the runtime value type conflicts with the
  # declared type (e.g., a list value for a :string attribute), runtime
  # inference takes precedence to avoid Xandra encoding errors.
  #
  # Public so the read path (QueryBuilder.filter_to_cql/3) can type filter
  # parameters identically to the write path.
  @doc false
  @spec wrap_typed(term(), atom() | String.t(), %{(atom() | String.t()) => String.t()}) ::
          {String.t(), term()} | nil
  def wrap_typed({type_str, _value} = typed, _key, _cql_types) when is_binary(type_str),
    do: typed

  # nil — wrapped as typed nil so Xandra's encode_query_value/1 handles it.
  # Raw nil would hit encode_query_value(nil) which has no matching clause.
  def wrap_typed(nil, _key, _cql_types), do: {"text", nil}

  # Boolean — always "boolean"
  def wrap_typed(value, _key, _cql_types) when is_boolean(value),
    do: {"boolean", value}

  # Float — use declared type (float vs double matters for ScyllaDB)
  def wrap_typed(value, key, cql_types) when is_float(value) do
    declared = Map.get(cql_types, key) || Map.get(cql_types, to_string(key))
    cql_type = if declared in ["float", "double"], do: declared, else: "double"
    {cql_type, value}
  end

  # Integer — use declared type or default to "bigint"
  def wrap_typed(value, key, cql_types) when is_integer(value) do
    declared = Map.get(cql_types, key) || Map.get(cql_types, to_string(key))

    cql_type =
      if declared in ["bigint", "int", "smallint", "tinyint", "counter", "varint"],
        do: declared,
        else: "bigint"

    {cql_type, value}
  end

  # Atom — convert to string, use declared type or default to "text"
  def wrap_typed(value, key, cql_types) when is_atom(value) do
    cql_type = Map.get(cql_types, key) || Map.get(cql_types, to_string(key), "text")
    {cql_type, Atom.to_string(value)}
  end

  # Binary — use declared type or default to "text"
  def wrap_typed(value, key, cql_types) when is_binary(value) do
    cql_type = Map.get(cql_types, key) || Map.get(cql_types, to_string(key), "text")
    {cql_type, value}
  end

  # List — must be wrapped as a list-compatible type for Xandra
  def wrap_typed(value, key, cql_types) when is_list(value) do
    declared = Map.get(cql_types, key) || Map.get(cql_types, to_string(key))

    cql_type =
      if declared && String.starts_with?(declared, "list") do
        declared
      else
        "list<text>"
      end

    {cql_type, value}
  end

  # Structs — must come before is_map since structs are maps.
  # These pass through unchanged; connection.ex typed_params handles wrapping.
  def wrap_typed(%DateTime{} = value, _key, _cql_types), do: value
  def wrap_typed(%Date{} = value, _key, _cql_types), do: value
  def wrap_typed(%Time{} = value, _key, _cql_types), do: value
  def wrap_typed(%Decimal{} = value, _key, _cql_types), do: value
  def wrap_typed(%MapSet{} = value, _key, _cql_types), do: value

  # Map — must be wrapped as a map-compatible type for Xandra
  def wrap_typed(value, key, cql_types) when is_map(value) do
    declared = Map.get(cql_types, key) || Map.get(cql_types, to_string(key))

    cql_type =
      if declared && String.starts_with?(declared, "map") do
        declared
      else
        "map<text, text>"
      end

    {cql_type, value}
  end

  # Catch-all: structs and unknown types pass through unchanged.
  # connection.ex typed_params handles struct wrapping (DateTime, Date, etc.).
  def wrap_typed(value, _key, _cql_types), do: value

  # ============================================================================
  # Ash.Extension callbacks
  # ============================================================================
  # Ash's generic mix tasks (codegen/migrate/setup/reset/rollback/tear_down/
  # install) dispatch to these. The data layer module is what gets discovered
  # as an extension, so the callbacks live here; the real implementation is
  # kept in `AshScylla.Extension` and forwarded to below.

  @impl Ash.Extension
  def codegen(argv) do
    AshScylla.MigrationGenerator.generate(AshScylla.Extension.parse_codegen_argv(argv))
  end

  @impl Ash.Extension
  def setup(argv), do: AshScylla.Extension.setup(argv)

  @impl Ash.Extension
  def migrate(argv), do: AshScylla.Extension.migrate(argv)

  @impl Ash.Extension
  def install(igniter, module, type, location, argv),
    do: AshScylla.Extension.install(igniter, module, type, location, argv)

  @impl Ash.Extension
  def reset(argv), do: AshScylla.Extension.reset(argv)

  @impl Ash.Extension
  def rollback(argv), do: AshScylla.Extension.rollback(argv)

  @impl Ash.Extension
  def tear_down(argv), do: AshScylla.Extension.tear_down(argv)
end
