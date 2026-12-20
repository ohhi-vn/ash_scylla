defmodule AshScylla.Search.Indexer do
  @moduledoc """
  Index management coordinator.

  Orchestrates indexing, updating, and deleting documents in the inverted index.
  Delegates to `Builder`, `Updater`, and `Deleter` sub-modules.

  Fields are identified by name, so partial updates only ever touch the
  fields present in the given map. Postings are stored at document level:
  a term shared across fields is stored once with its summed frequency, and
  updates recompute those totals from the per-field maps.

  Each field's analyzed token sequence also yields synthetic phrase bigrams
  (adjacent token pairs), indexed alongside the real terms so phrase queries
  can require adjacency. Bigrams never enter `search_doc_stats`: they are not
  vocabulary terms and must not affect document frequency or length.

  ## Usage

      # Index a new document
      Indexer.index(repo, keyspace, post_id, %{title: "Hello World", body: "Elixir is great"})

      # Update a document
      Indexer.update(repo, keyspace, post_id, %{title: "Updated Title", body: "New content"})

      # Delete a document
      Indexer.delete(repo, keyspace, post_id)
  """

  alias AshScylla.Identifier
  alias AshScylla.Search.Analyzer
  alias AshScylla.Search.DocStats
  alias AshScylla.Search.Indexer.{Builder, Deleter, Updater}
  alias AshScylla.Search.Storage

  @type field_map :: %{optional(atom() | String.t()) => String.t()}

  @doc """
  Indexes a new document into the inverted index.

  Accepts a map of field names to text values. Each field is analyzed
  (tokenized, normalized, stemmed); the per-field maps are aggregated into
  document-level postings and written in a single batch.

  Returns `:ok` on success or `{:error, reason}` on failure.
  """
  @spec index(module(), String.t(), String.t(), field_map(), keyword()) :: :ok | {:error, term()}
  def index(repo, keyspace, post_id, fields, opts \\ []) when is_map(fields) do
    with {:ok, uuid} <- Identifier.validate_uuid(post_id),
         analyzed = analyze_fields(fields, opts),
         :ok <- Builder.index(repo, keyspace, uuid, analyzed) do
      term_freqs = analyzed |> Storage.sum_field_maps() |> Storage.unigrams() |> Map.to_list()

      # An empty document writes nothing; statistics must not count it.
      if term_freqs == [] do
        :ok
      else
        DocStats.record_document(repo, keyspace, uuid, term_freqs)
      end
    end
  end

  @doc """
  Updates a document's indexed terms.

  Reads the stored per-field maps, applies the newly analyzed text for every
  field present in the map, recomputes document-level totals, and writes only
  the changed postings. Fields omitted from the map are left untouched.
  """
  @spec update(module(), String.t(), String.t(), field_map(), keyword()) :: :ok | {:error, term()}
  def update(repo, keyspace, post_id, fields, opts \\ [])

  def update(_repo, _keyspace, _post_id, fields, _opts) when fields == %{} do
    :ok
  end

  def update(repo, keyspace, post_id, fields, opts) when is_map(fields) do
    with {:ok, uuid} <- Identifier.validate_uuid(post_id),
         {:ok, stored_maps} <- Storage.fetch_field_maps(repo, keyspace, uuid) do
      provided = analyze_fields(fields, opts)

      merged_old = Storage.sum_field_maps(stored_maps)

      merged_new =
        stored_maps
        |> Map.drop(Map.keys(provided))
        |> Map.merge(provided)
        |> Storage.sum_field_maps()

      {upserts, deletes} = diff_totals(merged_old, merged_new)

      nothing_changed? =
        upserts == [] and deletes == [] and
          Map.take(stored_maps, Map.keys(provided)) ==
            Map.new(provided, fn {field, terms} -> {field, Map.new(terms)} end)

      if nothing_changed? do
        :ok
      else
        with :ok <-
               Updater.apply_diff(repo, keyspace, uuid, upserts, deletes, provided, stored_maps) do
          # Statistics track vocabulary (unigram) terms only: phrase bigrams
          # are synthetic and have no document frequency or length.
          old_unigrams = Storage.unigrams(merged_old)
          new_unigrams = Storage.unigrams(merged_new)

          df_deltas = df_deltas(old_unigrams, new_unigrams)

          length_delta =
            sum_tfs(Map.to_list(new_unigrams)) - sum_tfs(Map.to_list(old_unigrams))

          DocStats.apply_update(repo, keyspace, uuid, df_deltas, length_delta)
        end
      end
    end
  end

  # Document frequency counts documents containing a term, so it changes only
  # when a term appears or disappears entirely — not on frequency changes.
  defp df_deltas(merged_old, merged_new) do
    all_terms =
      MapSet.union(MapSet.new(Map.keys(merged_old)), MapSet.new(Map.keys(merged_new)))

    Enum.flat_map(all_terms, fn term ->
      old_tf = Map.get(merged_old, term, 0)
      new_tf = Map.get(merged_new, term, 0)

      cond do
        old_tf == 0 and new_tf > 0 -> [{term, 1}]
        old_tf > 0 and new_tf == 0 -> [{term, -1}]
        true -> []
      end
    end)
  end

  defp sum_tfs(term_freqs), do: Enum.reduce(term_freqs, 0, fn {_t, tf}, acc -> acc + tf end)

  # Terms whose merged total dropped to zero are deleted; every other change
  # (new terms, frequency changes in either direction) is upserted.
  defp diff_totals(merged_old, merged_new) do
    all_terms = MapSet.union(MapSet.new(Map.keys(merged_old)), MapSet.new(Map.keys(merged_new)))

    Enum.reduce(all_terms, {[], []}, fn term, {upserts, deletes} ->
      old_tf = Map.get(merged_old, term, 0)
      new_tf = Map.get(merged_new, term, 0)

      cond do
        new_tf == old_tf -> {upserts, deletes}
        new_tf > 0 -> {[{term, new_tf} | upserts], deletes}
        true -> {upserts, [term | deletes]}
      end
    end)
  end

  @doc """
  Removes a document entirely from the inverted index.
  """
  @spec delete(module(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete(repo, keyspace, post_id) do
    Deleter.delete(repo, keyspace, post_id)
  end

  @doc """
  Removes a single field from the index for a document. Shared terms keep
  their contributions from remaining fields.
  """
  @spec delete_field(module(), String.t(), String.t(), atom() | String.t()) ::
          :ok | {:error, term()}
  def delete_field(repo, keyspace, post_id, field_name) do
    Deleter.delete_field(repo, keyspace, post_id, field_name)
  end

  defp analyze_fields(fields, opts) do
    Map.new(fields, fn {field_name, text} ->
      {to_string(field_name), analyze_field(text, opts)}
    end)
  end

  # A field's indexed terms: unigram frequencies plus the frequencies of the
  # synthetic adjacent-pair bigrams, sorted for deterministic CQL output.
  defp analyze_field(text, opts) do
    tokens = Analyzer.analyze_with_positions(text, opts)

    tokens
    |> Enum.frequencies()
    |> Map.merge(tokens |> Storage.bigrams() |> Enum.frequencies())
    |> Enum.sort_by(&elem(&1, 0))
  end
end
