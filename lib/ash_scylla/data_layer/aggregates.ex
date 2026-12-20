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

defmodule AshScylla.DataLayer.Aggregates do
  @moduledoc """
  The aggregates of a read.

  Two paths compute them:

    * the **grouped** path — the default — computes the aggregate of every
      record with a *single* statement over the related table:

          SELECT <foreign key>, COUNT(*) FROM <related>
          WHERE <foreign key> IN (<the read's primary keys>)
          GROUP BY <foreign key>

      The statement count of a read that carries an aggregate therefore does
      not grow with the number of records the read returned.

    * the **per-record** path computes the aggregate of each record with a
      statement of its own. It is kept selectable — and is the reference the
      grouped path is tested against — through the
      `:relationship_aggregate_strategy` application environment variable:

          config :ash_scylla, relationship_aggregate_strategy: :per_record

  The grouped path serves the relationship types whose foreign key can be
  compared with the read's own keys: `belongs_to`, `has_many` and `has_one`.
  A relationship of any other type is answered with the aggregate's default
  value, and the data layer reports the capability as unsupported through
  `AshScylla.DataLayer.can?/2`.
  """

  alias Ash.Resource.Info
  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.QueryBuilder
  alias AshScylla.DataLayer.Types

  @supported_relationship_types [:belongs_to, :has_many, :has_one]

  @doc """
  The relationship types the grouped aggregate path serves.
  """
  @spec supported_relationship_types() :: [:belongs_to | :has_many | :has_one, ...]
  def supported_relationship_types, do: @supported_relationship_types

  @doc """
  Returns true when the relationship is one the grouped path serves.
  """
  @spec supported_relationship?(term()) :: boolean()
  def supported_relationship?(%{type: type}) when is_atom(type) do
    type in @supported_relationship_types
  end

  def supported_relationship?(_relationship), do: false

  @doc """
  Attaches the aggregates of a read to the records the read returned.
  """
  @spec attach(list(), list(), module(), module() | nil, keyword()) :: list()
  def attach(records, [], _resource, _repo, _opts), do: records

  def attach(records, _aggregates, _resource, nil, _opts), do: records

  def attach(records, aggregates, resource, repo, opts) do
    case strategy() do
      :per_record -> attach_per_record(records, aggregates, resource, repo, opts)
      _grouped -> attach_grouped(records, aggregates, resource, repo, opts)
    end
  end

  @doc """
  The strategy the relationship aggregates are computed with.
  """
  @spec strategy() :: :grouped | :per_record
  def strategy do
    Application.get_env(:ash_scylla, :relationship_aggregate_strategy, :grouped)
  end

  # ── The grouped path ───────────────────────────────────────────────────────

  defp attach_grouped(records, aggregates, resource, repo, opts) do
    Enum.reduce(aggregates, records, fn aggregate, records ->
      case aggregate do
        %{relationship_path: []} ->
          # An aggregate that does not traverse a relationship has nothing to
          # group by — it is computed per record.
          attach_per_record_aggregate(records, aggregate, resource, repo, opts)

        _ ->
          case grouped_values(records, aggregate, resource, repo, opts) do
            {:ok, values} -> merge_values(records, aggregate, values, resource)
            :error -> merge_default(records, aggregate)
          end
      end
    end)
  end

  # The values of one aggregate, computed with a single statement.
  #
  # An aggregate that does not traverse a relationship has nothing to group
  # by — it is computed per record, and never reaches this function.
  defp grouped_values(records, %{relationship_path: path} = aggregate, resource, repo, opts) do
    related = Info.related(resource, path)
    relationship = Info.relationship(resource, List.first(path))

    cond do
      is_nil(related) or is_nil(relationship) ->
        :error

      not supported_relationship?(relationship) ->
        :error

      true ->
        source_attribute = relationship.source_attribute

        keys =
          records
          |> Enum.map(&Map.get(&1, source_attribute))
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        if keys == [] do
          {:ok, %{}}
        else
          grouped_statement(records, aggregate, related, relationship, keys, repo, opts)
        end
    end
  end

  defp grouped_statement(
         _records,
         aggregate,
         related,
         relationship,
         keys,
         repo,
         opts
       ) do
    destination_attribute = relationship.destination_attribute

    cql_field = aggregate_field_to_cql(aggregate, related)

    placeholders = Enum.map_join(1..length(keys)//1, ", ", fn _ -> "?" end)

    query =
      IO.iodata_to_binary([
        "SELECT ",
        QueryBuilder.cql_identifier(destination_attribute),
        ", ",
        cql_field,
        " FROM ",
        DataLayer.qualified_table(related),
        " WHERE ",
        QueryBuilder.cql_identifier(destination_attribute),
        " IN (",
        placeholders,
        ") GROUP BY ",
        QueryBuilder.cql_identifier(destination_attribute)
      ])

    params =
      Enum.map(keys, fn key ->
        DataLayer.wrap_typed(key, destination_attribute, DataLayer.attr_cql_type_map(related))
      end)

    case repo.query(query, params, opts) do
      {:ok, %Xandra.Page{content: content}} when is_list(content) ->
        {:ok,
         content
         |> Enum.flat_map(fn
           [key, value] -> [{normalize_key(key, related, destination_attribute), value}]
           _other -> []
         end)
         |> Map.new()}

      _ ->
        :error
    end
  end

  # A UUID column is read back as its 16-byte binary form, while the record
  # carries the string form — the two have to be brought into the same shape
  # before they can be matched.
  @spec normalize_key(term(), module(), atom()) :: term()
  defp normalize_key(value, related, attribute) do
    uuid_fields = DataLayer.uuid_attribute_names(related)

    if attribute in uuid_fields and is_binary(value) and byte_size(value) == 16 do
      case Types.uuid_binary_to_string(value) do
        {:ok, string} -> string
        _ -> value
      end
    else
      value
    end
  end

  defp merge_values(records, aggregate, values, resource) do
    source_attribute = source_attribute(aggregate, resource)

    Enum.map(records, fn record ->
      key = Map.get(record, source_attribute)

      value =
        case Map.fetch(values, key) do
          {:ok, value} when not is_nil(value) -> value
          _ -> aggregate.default_value
        end

      Map.update!(record, :aggregates, &Map.put(&1, aggregate.name, value))
    end)
  end

  defp merge_default(records, aggregate) do
    Enum.map(records, fn record ->
      Map.update!(record, :aggregates, &Map.put(&1, aggregate.name, aggregate.default_value))
    end)
  end

  # The attribute of the record the aggregate is grouped by.
  #
  # For a `belongs_to` relationship it is the record's foreign key; for a
  # `has_many` or `has_one` relationship it is the record's primary key.
  @spec source_attribute(map(), module()) :: atom() | nil
  defp source_attribute(%{relationship_path: []}, _resource), do: nil

  defp source_attribute(%{relationship_path: path}, resource) do
    relationship = Info.relationship(resource, List.first(path))
    relationship && relationship.source_attribute
  end

  # ── The per-record path ────────────────────────────────────────────────────

  defp attach_per_record(records, aggregates, resource, repo, opts) do
    pkey = Info.primary_key(resource)

    # Compute each record's aggregates concurrently. The per-record path
    # issues one statement per record, so a page of N records would
    # otherwise be N sequential round trips.
    max_concurrency = System.schedulers_online()

    {records, _errors} =
      records
      |> Task.async_stream(
        fn record ->
          pk_values = Map.take(record, pkey)

          agg_values =
            Enum.reduce(aggregates, %{}, fn aggregate, acc ->
              case compute_record_aggregate(aggregate, pk_values, resource, repo, opts) do
                {:ok, value} ->
                  Map.put(acc, aggregate.name, value)

                :error ->
                  Map.put(acc, aggregate.name, aggregate.default_value)
              end
            end)

          {record, agg_values}
        end,
        max_concurrency: max_concurrency,
        ordered: true,
        on_timeout: :kill_task
      )
      |> Enum.reduce({[], []}, fn
        {:ok, {record, agg_values}}, {acc_records, acc_errors} ->
          updated = Map.update!(record, :aggregates, &Map.merge(&1, agg_values))
          {[updated | acc_records], acc_errors}

        {:exit, reason}, {acc_records, acc_errors} ->
          # A timed-out/aborted task (on_timeout: :kill_task) surfaces as
          # {:exit, reason}. Fall back to the default aggregate values for
          # the affected record rather than failing the entire read.
          {acc_records, [reason | acc_errors]}

        {:error, reason}, {acc_records, acc_errors} ->
          {acc_records, [reason | acc_errors]}
      end)

    Enum.reverse(records)
  end

  # The value of one aggregate for every record, computed with a statement
  # per record.
  @spec attach_per_record_aggregate(list(), map(), module(), module(), keyword()) :: list()
  defp attach_per_record_aggregate(records, aggregate, resource, repo, opts) do
    pkey = Info.primary_key(resource)

    Enum.map(records, fn record ->
      pk_values = Map.take(record, pkey)

      value =
        case compute_record_aggregate(aggregate, pk_values, resource, repo, opts) do
          {:ok, value} -> value
          :error -> aggregate.default_value
        end

      Map.update!(record, :aggregates, &Map.put(&1, aggregate.name, value))
    end)
  end

  defp compute_record_aggregate(aggregate, pk_values, resource, repo, opts) do
    %{kind: kind, field: field, relationship_path: path} = aggregate

    if path == [] do
      # Same-table aggregate: SELECT COUNT(*) FROM table WHERE pk = ?
      compute_same_table_aggregate(kind, field, resource, repo, opts, pk_values)
    else
      # Relationship aggregate: traverse to related table
      compute_related_table_aggregate(kind, field, path, resource, repo, opts, pk_values)
    end
  end

  defp compute_same_table_aggregate(kind, field, resource, repo, opts, pk_values) do
    table = DataLayer.qualified_table(resource)
    {pk_where, pk_params} = build_pk_where_clause_from_map(pk_values, resource)
    cql_field = aggregate_field_to_cql(%{kind: kind, field: field}, resource)

    query =
      IO.iodata_to_binary([
        "SELECT ",
        cql_field,
        " FROM ",
        table,
        " WHERE ",
        pk_where
      ])

    case repo.query(query, pk_params, opts) do
      {:ok, %Xandra.Page{content: [[value]]}} when not is_nil(value) ->
        {:ok, value}

      _ ->
        :error
    end
  end

  defp compute_related_table_aggregate(
         kind,
         field,
         path,
         resource,
         repo,
         opts,
         pk_values
       ) do
    # Resolve the relationship chain to find the destination resource
    related = Info.related(resource, path)
    relationship = Info.relationship(resource, List.first(path))

    related_table = DataLayer.qualified_table(related)

    case relationship.type do
      :belongs_to ->
        # Source has the foreign key that references the destination
        fk_value = Map.get(pk_values, relationship.source_attribute)
        dest_pkey = Info.primary_key(related)

        if length(dest_pkey) == 1 do
          [pk_col] = dest_pkey
          cql_field = aggregate_field_to_cql(%{kind: kind, field: field}, related)

          query =
            IO.iodata_to_binary([
              "SELECT ",
              cql_field,
              " FROM ",
              related_table,
              " WHERE ",
              QueryBuilder.cql_identifier(pk_col),
              " = ?"
            ])

          case repo.query(query, [fk_value], opts) do
            {:ok, %Xandra.Page{content: [[value]]}} when not is_nil(value) ->
              {:ok, value}

            _ ->
              :error
          end
        else
          :error
        end

      _ ->
        # The other relationship types are served by the grouped path.
        :error
    end
  end

  # ── Shared helpers ─────────────────────────────────────────────────────────

  @doc """
  The CQL expression an aggregate is computed over.

  A `count` may be computed over the whole row (`COUNT(*)`) or over a field;
  every other aggregate has to name the field it is computed over — CQL has
  no `SUM(*)`, and an aggregate over the whole row would be a statement the
  server rejects.
  """
  @spec aggregate_field_to_cql(map(), module()) :: String.t()
  def aggregate_field_to_cql(%{kind: :count, field: nil}, _resource), do: "COUNT(*)"

  def aggregate_field_to_cql(%{kind: :count, field: field}, _resource) do
    "COUNT(#{QueryBuilder.cql_identifier(field)})"
  end

  def aggregate_field_to_cql(%{kind: kind, field: field}, resource) do
    field = resolve_aggregate_field!(field, kind, resource)
    "#{String.upcase(to_string(kind))}(#{field})"
  end

  @doc """
  Resolves the column an aggregate is computed over.

  Raises when the aggregate does not name a field: `SUM(*)`, `AVG(*)` and
  friends are not valid CQL, and an aggregate over the whole row would
  silently be a different aggregate.
  """
  @spec resolve_aggregate_field!(term(), atom(), module()) :: String.t()
  def resolve_aggregate_field!(nil, kind, resource) do
    raise AshScylla.Error,
      message:
        "A #{String.upcase(to_string(kind))} aggregate of #{inspect(resource)} does not " <>
          "name the field it is computed over. CQL has no #{String.upcase(to_string(kind))}(*) — " <>
          "an aggregate has to be computed over a concrete field."
  end

  def resolve_aggregate_field!(%{name: name}, _kind, _resource) when is_atom(name) do
    QueryBuilder.cql_identifier(name)
  end

  def resolve_aggregate_field!(field, _kind, _resource) when is_atom(field) do
    QueryBuilder.cql_identifier(field)
  end

  def resolve_aggregate_field!(field, kind, resource) do
    raise AshScylla.Error,
      message:
        "The field of a #{String.upcase(to_string(kind))} aggregate of #{inspect(resource)} " <>
          "cannot be resolved to a column: #{inspect(field)}."
  end

  defp build_pk_where_clause_from_map(pk_values, resource) do
    pkey = Info.primary_key(resource)
    attrs = Info.attributes(resource)
    uuid_fields = DataLayer.uuid_attribute_names(resource)

    clauses =
      pkey
      |> Enum.filter(fn key -> Map.has_key?(pk_values, key) end)
      |> Enum.map(fn key ->
        value = Map.get(pk_values, key)
        attr = Enum.find(attrs, &(&1.name == key))

        param =
          if key in uuid_fields and is_binary(value) do
            case Types.uuid_string_to_binary(value) do
              {:ok, binary} -> {"uuid", binary}
              _ -> value
            end
          else
            value
          end

        {QueryBuilder.cql_identifier(key), param, attr}
      end)

    where =
      Enum.map_join(clauses, " AND ", fn {name, _param, _attr} -> "#{name} = ?" end)

    params = Enum.map(clauses, fn {_name, param, _attr} -> param end)

    {where, params}
  end
end
