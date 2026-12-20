defmodule AshScylla.Search.Query.Ranking do
  @moduledoc """
  Ranking and relevance scoring for search results.

  Supports two scoring strategies:

    * `:tf` — Simple Term Frequency scoring
    * `:tfidf` — TF-IDF (Term Frequency × Inverse Document Frequency)
    * `:bm25` — BM25 (Okapi BM25) probabilistic relevance scoring

  ## BM25 Formula

      score(D, Q) = Σ IDF(qi) × (tf(qi, D) × (k1 + 1)) / (tf(qi, D) + k1 × (1 − b + b × (|D| / avgdl)))

  Where:
    * tf(qi, D) = term frequency of term qi in document D
    * |D| = document length (see `:doc_lengths` below)
    * avgdl = average document length across the collection
    * k1 = term frequency saturation (default 1.2)
    * b = length normalization (default 0.75)

  ## Phrase terms

  Phrase bigrams (synthetic terms joining adjacent tokens) arrive in the
  result's term scores alongside ordinary terms. They have no document
  frequency of their own, so `:tfidf`/`:bm25` score each matched bigram as
  its frequency scaled by the average IDF of its two constituent terms. The
  default `:tf` strategy simply accumulates the bigram frequency, so an
  adjacent in-order phrase always scores above the same words scattered.

  ## Document length limitation

  The inverted index does not store full document lengths. When `:doc_lengths`
  is not supplied, BM25 approximates |D| as the total frequency of the
  *matched* terms only, which skews length normalization. For best results,
  pass `%{post_id => length}` via the `:doc_lengths` option (lengths measured
  with the same analysis used at indexing time).
  """

  alias AshScylla.Search.Storage

  @type result :: {String.t(), float(), [{String.t(), non_neg_integer()}]}

  @doc """
  Ranks results using the specified strategy.

  Returns a list of `{post_id, score, term_scores}` tuples sorted by
  descending score.

  ## Options

    * `:strategy` — `:tf` (default), `:tfidf`, or `:bm25`
    * `:k1` — BM25 k1 parameter (default 1.2)
    * `:b` — BM25 b parameter (default 0.75)
    * `:total_docs` — total document count (for IDF; derived from results when omitted)
    * `:doc_freqs` — %{term => doc_freq} map keyed by analyzed terms (derived when omitted)
    * `:avg_doc_length` — average document length (derived when omitted)
    * `:doc_lengths` — %{post_id => length} map for BM25 length normalization
  """
  @spec rank(
          [{String.t(), [{String.t(), non_neg_integer()}]}],
          keyword()
        ) :: [result()]
  def rank(results, opts \\ []) do
    strategy = Keyword.get(opts, :strategy, :tf)

    case strategy do
      :tf -> rank_by_tf(results)
      :tfidf -> rank_by_tfidf(results, opts)
      :bm25 -> rank_by_bm25(results, opts)
      _ -> rank_by_tf(results)
    end
  end

  @doc """
  Computes the IDF (Inverse Document Frequency) for a term.

      IDF(t) = log(1 + (N − df(t) + 0.5) / (df(t) + 0.5))

  Where N is the total number of documents and df(t) is the number of
  documents containing the term.
  """
  @spec idf(non_neg_integer(), non_neg_integer()) :: float()
  def idf(total_docs, doc_freq) when total_docs > 0 and doc_freq > 0 do
    :math.log(1 + (total_docs - doc_freq + 0.5) / (doc_freq + 0.5))
  end

  def idf(_total_docs, 0), do: 0.0
  def idf(0, _doc_freq), do: 0.0

  defp rank_by_tf(results) do
    results
    |> Enum.map(fn {post_id, term_scores} ->
      total_tf = term_scores |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      {post_id, total_tf / 1, term_scores}
    end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
  end

  defp rank_by_tfidf(results, opts) do
    total_docs = Keyword.get(opts, :total_docs, 1)
    doc_freqs = Keyword.get(opts, :doc_freqs, %{})

    results
    |> Enum.map(fn {post_id, term_scores} ->
      # Single pass: ordinary terms score by IDF × tf, phrase bigrams score by
      # tf × the average IDF of their constituents.
      score =
        Enum.reduce(term_scores, 0.0, fn {term, tf}, acc ->
          case Storage.split_bigram(term) do
            {left, right} ->
              acc + bigram_weight(left, right, tf, doc_freqs, total_docs)

            nil ->
              acc + max(idf(total_docs, Map.get(doc_freqs, term, 1)), 0.0) * tf
          end
        end)

      {post_id, score, term_scores}
    end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
  end

  defp rank_by_bm25(results, opts) do
    total_docs = Keyword.get(opts, :total_docs, 1)
    doc_freqs = Keyword.get(opts, :doc_freqs, %{})
    avg_doc_length = Keyword.get(opts, :avg_doc_length, 1.0)
    doc_lengths = Keyword.get(opts, :doc_lengths, %{})
    k1 = Keyword.get(opts, :k1, 1.2)
    b = Keyword.get(opts, :b, 0.75)

    results
    |> Enum.map(fn {post_id, term_scores} ->
      {unigrams, bigrams} = split_phrase_terms(term_scores)

      # Synthetic bigrams are not part of the document's real length.
      doc_length =
        Map.get_lazy(doc_lengths, post_id, fn ->
          Enum.sum(Enum.map(unigrams, &elem(&1, 1)))
        end)

      score =
        unigrams
        |> Enum.map(fn {term, tf} ->
          df = Map.get(doc_freqs, term, 1)
          idf_val = max(idf(total_docs, df), 0.0)

          bm25 =
            tf * (k1 + 1) / (tf + k1 * (1 - b + b * (doc_length / max(avg_doc_length, 1))))

          idf_val * bm25
        end)
        |> Enum.sum()
        |> Kernel.+(phrase_bonus(bigrams, doc_freqs, total_docs))

      {post_id, score, term_scores}
    end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
  end

  defp split_phrase_terms(term_scores) do
    Enum.split_with(term_scores, fn {term, _tf} -> not Storage.bigram?(term) end)
  end

  # Each matched bigram contributes its frequency scaled by the average IDF of
  # its constituent terms; bigrams themselves carry no document frequency.
  defp phrase_bonus(bigrams, doc_freqs, total_docs) do
    Enum.reduce(bigrams, 0.0, fn {bigram, tf}, acc ->
      case Storage.split_bigram(bigram) do
        {left, right} -> acc + bigram_weight(left, right, tf, doc_freqs, total_docs)
        nil -> acc
      end
    end)
  end

  defp bigram_weight(left, right, tf, doc_freqs, total_docs) do
    idf_left = max(idf(total_docs, Map.get(doc_freqs, left, 1)), 0.0)
    idf_right = max(idf(total_docs, Map.get(doc_freqs, right, 1)), 0.0)
    tf * (idf_left + idf_right) / 2
  end
end
