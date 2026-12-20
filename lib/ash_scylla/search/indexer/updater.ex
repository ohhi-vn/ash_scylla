defmodule AshScylla.Search.Indexer.Updater do
  @moduledoc """
  Applies aggregate-level index diffs for a document.

  Postings are stored at document level (one row per term with total
  frequency), while `search_post_fields` keeps per-field maps. An update:

    1. Computes the new merged document totals from the stored field maps and
       the newly analyzed fields
    2. Deletes posting rows whose total dropped to zero
    3. Upserts posting rows whose total changed
    4. Applies the same diff to the per-field postings of every updated field
    5. Rewrites the `search_post_fields` rows of every updated field

  This keeps multi-field documents correct even when a term is shared across
  fields (removing it from one field only lowers the total).
  """

  alias AshScylla.DataLayer.Types
  alias AshScylla.Identifier
  alias AshScylla.Search.Indexer.Builder
  alias AshScylla.Search.Indexer.Deleter
  alias AshScylla.Search.Storage

  @doc """
  Applies a precomputed diff between merged old and new document totals.

    * `upserts` — `[{"term", new_total}]` postings that are new or changed
    * `deletes` — `["term"]` postings removed entirely
    * `field_maps` — `%{"field" => [{term, tf}]}` analyzed maps of the fields
      being updated; fields with an empty list have their stored row deleted
    * `stored_field_maps` — `%{"field" => %{term => tf}}` maps as currently
      stored, used to diff the per-field postings exactly

  Returns `:ok` on success or `{:error, reason}` on failure.
  """
  @spec apply_diff(
          module(),
          String.t(),
          String.t(),
          [{String.t(), pos_integer()}],
          [String.t()],
          %{String.t() => [{String.t(), pos_integer()}]},
          %{String.t() => %{String.t() => pos_integer()}}
        ) :: :ok | {:error, term()}
  def apply_diff(repo, keyspace, post_id, upserts, deletes, field_maps, stored_field_maps) do
    with {:ok, uuid} <- Identifier.validate_uuid(post_id) do
      {field_upserts, field_deletes} = field_posting_changes(field_maps, stored_field_maps)

      with :ok <- delete_postings(repo, keyspace, uuid, deletes),
           :ok <- delete_field_postings(repo, keyspace, uuid, field_deletes),
           :ok <- upsert_postings(repo, keyspace, uuid, upserts),
           :ok <- upsert_field_postings(repo, keyspace, uuid, field_upserts) do
        write_fields(repo, keyspace, uuid, field_maps)
      end
    end
  end

  # Per-field posting diff: terms added or whose frequency changed are
  # upserted; terms no longer present in the field are deleted.
  defp field_posting_changes(field_maps, stored_field_maps) do
    Enum.reduce(field_maps, {%{}, []}, fn {field, terms}, {upserts, deletes} ->
      old = Map.get(stored_field_maps, field, %{})
      new = Map.new(terms)

      changed =
        for {term, tf} <- new, Map.get(old, term) != tf, do: {term, tf}

      removed = for term <- Map.keys(old), not Map.has_key?(new, term), do: {field, term}

      upserts = if changed == [], do: upserts, else: Map.put(upserts, field, changed)
      {upserts, deletes ++ removed}
    end)
  end

  defp delete_postings(repo, keyspace, uuid, terms) do
    Deleter.delete_postings(repo, keyspace, uuid, terms)
  end

  defp delete_field_postings(_repo, _keyspace, _uuid, []), do: :ok

  defp delete_field_postings(repo, keyspace, uuid, field_terms) do
    ks = Identifier.quote_name(keyspace)
    table = Identifier.quote_name("search_post_field_terms")

    Enum.reduce_while(field_terms, :ok, fn {field, term}, :ok ->
      shard = Storage.shard_for(term)

      query =
        "DELETE FROM #{ks}.#{table} " <>
          "WHERE field = ? AND term = ? AND shard = #{shard} AND post_id = ?"

      case repo.query(query, [field, term, uuid_param(uuid)]) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp upsert_postings(_repo, _keyspace, _uuid, []), do: :ok

  defp upsert_postings(repo, keyspace, uuid, upserts) do
    with {:ok, cql} <- Builder.build_postings_batch_cql(keyspace, uuid, Enum.sort(upserts)) do
      case repo.query(cql, []) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp upsert_field_postings(_repo, _keyspace, _uuid, field_upserts) when field_upserts == %{},
    do: :ok

  defp upsert_field_postings(repo, keyspace, uuid, field_upserts) do
    with {:ok, cql} <- Builder.build_field_postings_batch_cql(keyspace, uuid, field_upserts) do
      case repo.query(cql, []) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Full-map overwrite per updated field: additions, frequency changes, and
  # removals are all reflected, so stale entries can never accumulate.
  defp write_fields(repo, keyspace, uuid, field_maps) do
    ks = Identifier.quote_name(keyspace)
    table = Identifier.quote_name("search_post_fields")

    Enum.reduce_while(field_maps, :ok, fn {field, terms}, :ok ->
      result =
        if terms == [] do
          repo.query("DELETE FROM #{ks}.#{table} WHERE post_id = ? AND field = ?", [
            uuid_param(uuid),
            field
          ])
        else
          map_literal =
            terms
            |> Map.new(fn {term, tf} -> {term, tf} end)
            |> Enum.sort_by(&elem(&1, 0))
            |> Enum.map_join(", ", fn {term, tf} -> "#{Builder.cql_string(term)}: #{tf}" end)

          cql =
            "UPDATE #{ks}.#{table} SET terms = {#{map_literal}} WHERE post_id = ? AND field = ?"

          repo.query(cql, [uuid_param(uuid), field])
        end

      case result do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Xandra binds uuid params as 16-byte binaries; uuid strings must be
  # converted the same way the data layer does for resource queries.
  defp uuid_param(uuid) do
    case Types.uuid_string_to_binary(uuid) do
      {:ok, binary} -> binary
      :error -> uuid
    end
  end
end
