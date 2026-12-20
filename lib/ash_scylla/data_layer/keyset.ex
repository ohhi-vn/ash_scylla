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

defmodule AshScylla.DataLayer.Keyset do
  @moduledoc """
  Keyset pagination for the ScyllaDB data layer.

  Ash delegates keyset pagination to the data layer when the data layer
  reports `:keyset` support and `data_layer_keyset_by_default?/0` is true.
  It then puts the requested cursor into the query context — under
  `context.data_layer.keyset_opts` — and expects the data layer to constrain
  the query with it.

  This module owns that translation:

    * `from_context/1` finds the cursor and its direction in the context.
    * `resolve/3` decodes the cursor with the same format and validation
      `Ash.Page.Keyset` uses — size cap, safe term decoding, expression
      rejection, and casting values against the sorted fields — so the
      cursors the library hands out are exactly the cursors it accepts, and
      turns the decoded values into the clause the query builder renders.

  ## The shape of the clause

  A ScyllaDB row is addressed by its partition and then by its clustering
  columns, so a cursor can only be compared against the columns that make up
  the primary key.

  The library supports the shape ScyllaDB can actually order:

      PRIMARY KEY ((bucket), seq)

  The cursor identifies a row by its partition value and its clustering value,
  so the clause compares the two of them within the cursor's partition:

      bucket = ? AND seq > ?

  The partition key is therefore *restricted* by the clause, which is what
  lets ScyllaDB order the rows of that partition.

  A resource whose primary key is a single column (`PRIMARY KEY (id)`) has no
  clustering column: the rows of two different partitions cannot be ordered
  relative to one another in CQL — not even by their token, because `ORDER BY`
  is only allowed on clustering columns. Such a resource cannot be paginated
  with a keyset, and asking for one is refused with an explicit error rather
  than answered with a page that silently repeats or skips rows.

  A resource that declares more than one clustering column has the same
  problem: comparing a cursor against two clustering columns needs a
  disjunction across columns, which CQL does not have.
  """

  alias Ash.Error.Page, as: ErrorPage
  alias Ash.Resource.Info
  alias AshScylla.DataLayer.Dsl

  @type direction :: :after | :before

  @type request :: %{cursor: binary() | nil, direction: direction()}

  @type clause :: %{
          mode: :partition,
          columns: [atom()],
          values: [term()],
          direction: direction()
        }

  @type layout :: %{partition: atom(), clustering: atom(), order: atom()}

  @doc """
  Extracts the pagination cursor and its direction from a query context.

  Returns `nil` when the query is not paginated by a keyset at all.

  A query that *is* paginated by a keyset but carries no cursor — the first
  page of a paginated read — yields `%{cursor: nil, direction: :after}`: the
  data layer has to know that the read is a paginated one, because the rows it
  returns have to be ordered.

  ## Examples

      iex> AshScylla.DataLayer.Keyset.from_context(%{data_layer: %{keyset_opts: [after: "abc"]}})
      %{cursor: "abc", direction: :after}

      iex> AshScylla.DataLayer.Keyset.from_context(%{data_layer: %{keyset_opts: [limit: 5]}})
      %{cursor: nil, direction: :after}

      iex> AshScylla.DataLayer.Keyset.from_context(%{})
      nil

  """
  @spec from_context(map()) :: request() | nil
  def from_context(context) when is_map(context) do
    case keyset_opts(context) do
      nil ->
        nil

      opts ->
        cond do
          is_binary(opts[:after]) -> %{cursor: opts[:after], direction: :after}
          is_binary(opts[:before]) -> %{cursor: opts[:before], direction: :before}
          true -> %{cursor: nil, direction: :after}
        end
    end
  end

  def from_context(_context), do: nil

  @doc """
  Returns true when the context carries a keyset pagination request.

  A read that is paginated by a keyset has to return its rows in order, so the
  data layer asks this question before it decides how to build the statement.
  """
  @spec keyset_paginated?(map()) :: boolean()
  def keyset_paginated?(context), do: not is_nil(keyset_opts(context))

  # The pagination options Ash puts into the query context. They are a keyword
  # list, but a map is accepted as well so that the helper does not depend on
  # how the options were assembled.
  defp keyset_opts(context) do
    case context do
      %{data_layer: %{keyset_opts: opts}} when is_list(opts) -> Map.new(opts)
      %{data_layer: %{keyset_opts: opts}} when is_map(opts) -> opts
      _ -> nil
    end
  end

  @doc """
  The physical key layout of a resource, as far as keyset pagination is
  concerned.

  Returns `{:ok, %{partition: column, clustering: column, order: :asc | :desc}}`
  for a resource that declares one partition key and one clustering key, and
  `{:error, reason}` for every other shape.
  """
  @spec layout(module()) :: {:ok, layout()} | {:error, term()}
  def layout(resource) do
    partition = Dsl.partition_key(resource)
    clustering = Dsl.clustering_key(resource)

    case {partition, clustering} do
      {[partition_key], [%{name: clustering_key, order: order}]} ->
        {:ok, %{partition: partition_key, clustering: clustering_key, order: order}}

      {nil, []} ->
        {:error,
         AshScylla.Error.exception(
           message:
             "#{inspect(resource)} cannot be paginated with a keyset. Its primary key is " <>
               "#{inspect(Info.primary_key(resource))}, and a table whose primary key is a " <>
               "single column has no clustering column to order the rows by — ScyllaDB " <>
               "cannot order the rows of two different partitions. Declare the physical " <>
               "key layout with `partition_key` and `clustering_key` in the `scylla` block " <>
               "to paginate the resource, or read it without keyset pagination."
         )}

      {partition, clustering} ->
        {:error,
         AshScylla.Error.exception(
           message:
             "#{inspect(resource)} cannot be paginated with a keyset. Keyset pagination " <>
               "needs exactly one partition key and exactly one clustering key, but the " <>
               "`scylla` block declares partition key #{inspect(partition)} and clustering " <>
               "key #{inspect(clustering)}. A cursor is compared against the partition key " <>
               "and one clustering column; comparing two clustering columns would need a " <>
               "disjunction across columns, which CQL does not have."
         )}
    end
  end

  @doc """
  The clustering column of a resource's key layout, or `nil` when the resource
  does not declare one.
  """
  @spec clustering_column(module()) :: atom() | nil
  def clustering_column(resource) do
    case layout(resource) do
      {:ok, %{clustering: clustering}} -> clustering
      {:error, _reason} -> nil
    end
  end

  @doc """
  Returns true when the filters restrict the resource's partition key.

  ScyllaDB can only order the rows of a single partition, so a read that has
  to be ordered needs its partition key restricted by an equality (or an IN).
  """
  @spec partition_key_restricted?(module(), list()) :: boolean()
  def partition_key_restricted?(resource, filters) do
    case Dsl.partition_key(resource) do
      [partition] -> restricted_on?(filters, partition)
      _ -> false
    end
  end

  @doc """
  Decodes a cursor and builds the clause that selects the rows on the
  requested side of it.

  `sorts` is the query's sort — a list of `{field, direction}` pairs. The
  cursor identifies a row by the values of the sorted columns, so the sorted
  columns have to be the ones the cursor is compared against.

  Returns `{:error, %Ash.Error.Page.InvalidKeyset{}}` for a cursor that
  cannot be decoded, and an explicit `AshScylla.Error` for a query shape the
  clause cannot be built for.
  """
  @spec resolve(request(), module(), list()) :: {:ok, clause() | nil} | {:error, term()}
  def resolve(%{cursor: nil}, _resource, _sorts), do: {:ok, nil}

  def resolve(%{cursor: cursor, direction: direction}, resource, sorts) do
    sort_pairs = sort_pairs(sorts, resource)

    with {:ok, values} <- decode(cursor, resource, sort_pairs, direction),
         {:ok, layout} <- layout(resource) do
      build_clause(values, sort_pairs, layout, direction)
    end
  end

  # ── Decoding ───────────────────────────────────────────────────────────────

  # Decodes the cursor with the same validation `Ash.Page.Keyset` applies:
  # a size cap, safe term decoding, rejection of Ash expressions, an arity
  # match against the sort, and casting each value against its field type.
  # Invalid directions and sort shapes are rejected here as invalid keysets
  # instead of raising inside the decoder.
  @spec decode(binary(), module(), list(), direction()) ::
          {:ok, [term()]} | {:error, term()}
  defp decode(cursor, resource, sort_pairs, direction)
       when is_binary(cursor) and direction in [:after, :before] do
    with {:ok, values} <- decode_cursor_values(cursor, direction),
         :ok <- validate_sort_pairs(sort_pairs, values, cursor, direction) do
      cast_cursor_values(values, sort_pairs, resource, cursor, direction)
    end
  end

  defp decode(cursor, _resource, _sort_pairs, direction) do
    {:error, invalid_keyset(cursor, direction)}
  end

  # The cursor is the Base64 encoding of the `term_to_binary` of the record's
  # sort values — the format `Ash.Page.Keyset` writes and reads.
  defp decode_cursor_values(cursor, direction) do
    max_byte_size = Application.get_env(:ash, :max_keyset_byte_size, 10_240)

    with {:ok, decoded} <- Base.decode64(cursor),
         :ok <- check_keyset_size(decoded, max_byte_size),
         {:ok, term} <- safe_binary_to_term(decoded),
         :ok <- check_no_expression(term),
         true <- is_list(term) do
      {:ok, term}
    else
      _ -> {:error, invalid_keyset(cursor, direction)}
    end
  end

  # Compressed payloads (external term format tag 80) are never legitimate
  # keysets, and uncompressed payloads are bounded by their own byte size.
  defp check_keyset_size(<<131, 80, _::binary>>, _max), do: :error
  defp check_keyset_size(binary, max) when byte_size(binary) > max, do: :error
  defp check_keyset_size(_binary, _max), do: :ok

  defp check_no_expression(term) do
    case Ash.Expr.expr?(term) do
      true -> :error
      false -> :ok
    end
  end

  defp validate_sort_pairs(sort_pairs, values, cursor, direction) do
    valid? =
      length(sort_pairs) == length(values) and
        Enum.all?(sort_pairs, &valid_sort_pair?/1)

    case valid? do
      true -> :ok
      false -> {:error, invalid_keyset(cursor, direction)}
    end
  end

  defp valid_sort_pair?({field, direction})
       when is_atom(field) and
              direction in [
                :asc,
                :desc,
                :asc_nils_first,
                :asc_nils_last,
                :desc_nils_first,
                :desc_nils_last
              ] do
    true
  end

  defp valid_sort_pair?(_sort_pair), do: false

  defp cast_cursor_values(values, sort_pairs, resource, cursor, direction) do
    fields = Enum.map(sort_pairs, &elem(&1, 0))

    values
    |> Enum.zip(fields)
    |> Enum.reduce_while({:ok, []}, fn {value, field}, {:ok, acc} ->
      case cast_cursor_value(resource, field, value) do
        {:ok, casted} -> {:cont, {:ok, [casted | acc]}}
        :error -> {:halt, {:error, invalid_keyset(cursor, direction)}}
      end
    end)
    |> case do
      {:ok, casted} -> {:ok, Enum.reverse(casted)}
      {:error, _} = error -> error
    end
  end

  defp cast_cursor_value(_resource, _field, nil), do: {:ok, nil}

  defp cast_cursor_value(resource, field, value) do
    case Info.field(resource, field) do
      %{type: type, constraints: constraints} when not is_nil(type) ->
        case Ash.Type.cast_input(type, value, constraints) do
          {:ok, casted} -> {:ok, casted}
          _ -> :error
        end

      _ ->
        {:ok, value}
    end
  end

  defp safe_binary_to_term(binary) do
    {:ok, :erlang.binary_to_term(binary, [:safe])}
  rescue
    _error -> :error
  end

  defp invalid_keyset(cursor, direction) do
    ErrorPage.InvalidKeyset.exception(value: cursor, key: direction)
  end

  # ── Clause building ────────────────────────────────────────────────────────

  @spec build_clause([term()], list(), layout(), direction()) ::
          {:ok, clause()} | {:error, term()}
  defp build_clause(values, sort_pairs, layout, direction) do
    value_by_field = Map.new(Enum.zip(Enum.map(sort_pairs, &elem(&1, 0)), values))

    with {:ok, partition_value} <- fetch_value(value_by_field, layout.partition),
         {:ok, clustering_value} <- fetch_value(value_by_field, layout.clustering) do
      {:ok,
       %{
         mode: :partition,
         columns: [layout.partition, layout.clustering],
         values: [partition_value, clustering_value],
         direction: direction
       }}
    end
  end

  defp fetch_value(value_by_field, field) do
    case Map.fetch(value_by_field, field) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, unsupported_sort_error(field, Map.keys(value_by_field))}
    end
  end

  @doc """
  The sorted columns the cursor is compared against, as `{field, direction}`
  pairs.

  A query that is not sorted falls back to the primary key, which is what Ash
  sorts by when a read is paginated.
  """
  @spec sort_pairs(list(), module()) :: list()
  def sort_pairs(sorts, resource) when is_list(sorts) do
    pairs =
      Enum.map(sorts, fn
        {field, direction} when is_atom(field) -> {field, direction}
        %{field: field, direction: direction} -> {field, direction}
        %{field: field} -> {field, :asc}
        field when is_atom(field) -> {field, :asc}
      end)

    case pairs do
      [] -> Enum.map(Info.primary_key(resource), &{&1, :asc})
      pairs -> pairs
    end
  end

  def sort_pairs(_sorts, resource), do: Enum.map(Info.primary_key(resource), &{&1, :asc})

  @doc """
  The sorted columns of a query, as bare field names.
  """
  @spec sort_fields(list(), module()) :: list()
  def sort_fields(sorts, resource), do: Enum.map(sort_pairs(sorts, resource), &elem(&1, 0))

  @spec unsupported_sort_error(atom(), list()) :: AshScylla.Error.t()
  defp unsupported_sort_error(field, sorted) do
    AshScylla.Error.exception(
      message:
        "A keyset cursor is compared against the partition key and the clustering " <>
          "column of the resource's primary key, but the query is sorted by " <>
          "#{inspect(sorted)} — which does not include #{inspect(field)}. Sort the query " <>
          "by the primary key to paginate it with a keyset."
    )
  end

  # ── Partition key restriction ──────────────────────────────────────────────

  # Walks the filters looking for an equality (or an IN) on the partition key.
  #
  # A disjunction is *not* accepted: only one of its branches may restrict the
  # partition, so the partition is not restricted at all.
  @spec restricted_on?(list(), atom()) :: boolean()
  defp restricted_on?(filters, column) when is_list(filters) do
    Enum.any?(filters, &restricted_on?(&1, column))
  end

  defp restricted_on?(%Ash.Filter{expression: expression}, column) do
    restricted_on?(expression, column)
  end

  defp restricted_on?(%Ash.Query.BooleanExpression{op: :and, left: left, right: right}, column) do
    restricted_on?(left, column) and restricted_on?(right, column)
  end

  defp restricted_on?(%Ash.Query.BooleanExpression{}, _column), do: false

  defp restricted_on?(%{operator: operator, left: left}, column)
       when operator in [:eq, :==, :in] do
    column_name(left) == column
  end

  defp restricted_on?(%{op: operator, name: name}, column) when operator in [:eq, :==, :in] do
    name == column
  end

  defp restricted_on?(%{op: :and, left: left, right: right}, column) do
    restricted_on?(left, column) and restricted_on?(right, column)
  end

  defp restricted_on?(%{__function__?: true, arguments: arguments}, column) do
    Enum.any?(arguments, &restricted_on?(&1, column))
  end

  defp restricted_on?(_filter, _column), do: false

  defp column_name(%Ash.Query.Ref{attribute: %{name: name}}), do: name
  defp column_name(%Ash.Query.Ref{attribute: name}) when is_atom(name), do: name
  defp column_name(%{name: name}) when is_atom(name), do: name
  defp column_name(_other), do: nil
end
