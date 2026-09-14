defmodule AshScylla.Search.DocStats do
  @moduledoc """
  Maintains document statistics for the search engine in `search_doc_stats`.

  Statistics are counter-only rows under three scopes:

    * `("global", "total_docs")` — total number of indexed documents
    * `("term", term)` — the term's document frequency (number of documents
      containing the term, regardless of frequency)
    * `("doc", post_id)` — the document's length (total term frequency
      across all fields)

  Counters are incremented and decremented rather than set, so the indexer
  can maintain statistics in the same write path as postings without
  read-before-write. Document removal decrements the doc row to zero instead
  of deleting it (CQL counter tables do not support row deletes portably);
  a re-indexed document therefore keeps a correct length from zero.

  All write operations are applied in a single `UNLOGGED BATCH` (counter
  mutations only), and failures propagate to the caller. Statistics drift
  degrades only selectivity ordering and derived ranking accuracy — query
  correctness never depends on them.
  """

  alias AshScylla.Identifier
  alias AshScylla.Search.Indexer.Builder

  @total_docs_key "total_docs"

  @doc """
  Records a newly indexed document.

  `term_freqs` is the document-level `[{"term", tf}]` list. Bumps
  `total_docs` by one, each term's document frequency by one, and sets the
  document length (total term frequency).

  Returns `:ok` on success or `{:error, reason}` on failure.
  """
  @spec record_document(module(), String.t(), String.t(), [{String.t(), pos_integer()}]) ::
          :ok | {:error, term()}
  def record_document(repo, keyspace, post_id, term_freqs) do
    with {:ok, uuid} <- Identifier.validate_uuid(post_id) do
      ks = Identifier.quote_name(keyspace)
      length = sum_tfs(term_freqs)

      updates = [
        counter_update(ks, "global", @total_docs_key, 1),
        counter_update(ks, "doc", uuid, length)
        | Enum.map(term_freqs, fn {term, _tf} -> counter_update(ks, "term", term, 1) end)
      ]

      apply_updates(repo, keyspace, updates)
    end
  end

  @doc """
  Applies statistics deltas for an updated document.

    * `df_deltas` — `[{"term", delta}]` document frequency changes (+1 for
      newly matching terms, -1 for no-longer-matching terms)
    * `length_delta` — change in the document's total term frequency
      (may be negative)

  Returns `:ok` on success or `{:error, reason}` on failure.
  """
  @spec apply_update(module(), String.t(), String.t(), [{String.t(), integer()}], integer()) ::
          :ok | {:error, term()}
  def apply_update(repo, keyspace, post_id, df_deltas, length_delta) do
    with {:ok, uuid} <- Identifier.validate_uuid(post_id) do
      ks = Identifier.quote_name(keyspace)

      df_updates =
        Enum.map(df_deltas, fn {term, delta} -> counter_update(ks, "term", term, delta) end)

      updates =
        if length_delta == 0 do
          df_updates
        else
          df_updates ++ [counter_update(ks, "doc", uuid, length_delta)]
        end

      apply_updates(repo, keyspace, updates)
    end
  end

  @doc """
  Removes a document's statistics: `total_docs` -1, each term's document
  frequency -1, and the document length decremented to zero.

  Returns `:ok` on success or `{:error, reason}` on failure.
  """
  @spec remove_document(module(), String.t(), String.t(), [{String.t(), pos_integer()}]) ::
          :ok | {:error, term()}
  def remove_document(repo, keyspace, post_id, term_freqs) do
    # Empty documents are never counted by record_document/4 (see index/4),
    # so removal is a no-op for them.
    if term_freqs == [] do
      :ok
    else
      with {:ok, uuid} <- Identifier.validate_uuid(post_id) do
        ks = Identifier.quote_name(keyspace)
        length = sum_tfs(term_freqs)

        updates = [
          counter_update(ks, "global", @total_docs_key, -1),
          counter_update(ks, "doc", uuid, -length)
          | Enum.map(term_freqs, fn {term, _tf} -> counter_update(ks, "term", term, -1) end)
        ]

        apply_updates(repo, keyspace, updates)
      end
    end
  end

  defp sum_tfs(term_freqs), do: Enum.reduce(term_freqs, 0, fn {_term, tf}, acc -> acc + tf end)

  # Keyspace-qualified like the rest of the indexer's writes.
  defp counter_update(ks, scope, key, delta) when delta != 0 do
    table = Identifier.quote_name("search_doc_stats")

    "UPDATE #{ks}.#{table} SET count = count + #{delta} " <>
      "WHERE scope = #{Builder.cql_string(scope)} AND key = #{Builder.cql_string(key)}"
  end

  defp apply_updates(_repo, _keyspace, []), do: :ok

  # The statements are already keyspace-qualified; this clause exists for
  # symmetric handling of empty update lists.
  defp apply_updates(repo, _keyspace, updates) do
    cql = "BEGIN UNLOGGED BATCH\n#{Enum.join(updates, ";\n")};\nAPPLY BATCH;"

    case repo.query(cql, []) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
