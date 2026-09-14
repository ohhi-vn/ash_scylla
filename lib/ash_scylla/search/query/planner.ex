defmodule AshScylla.Search.Query.Planner do
  @moduledoc """
  Query planner that executes search queries against the inverted index.

  Takes a parsed query AST and:
    1. Analyzes each term from the query
    2. Looks up posting lists from `search_post_terms` — one multi-partition,
       fully-paged query per analyzed term (`shard IN (0..n-1)`); terms within
       a group are fetched concurrently
    3. Applies boolean operations (AND/OR/NOT)
    4. Returns a map of `%{post_id => [{term, tf}]}` for downstream ranking,
       keyed by the real analyzed terms so per-term statistics (doc frequency)
       remain usable

  ## Boolean semantics

    * `AND` groups (explicit or implicit) — intersection of all positive
      terms, minus documents matching any excluded term (`NOT term` or `-term`)
    * `OR` groups — union of branches; each branch is evaluated as an
      independent AND group
    * Phrases (`"phoenix framework"`) — matched as an unordered AND of their
      analyzed words. The index does not store token positions, so word order
      is not verified.
    * Stop words contribute nothing: a positive term that analyzes to zero
      terms is dropped, and a query with no remaining positive terms fails
      with `{:error, :missing_positive_term}`.
  """

  alias AshScylla.DataLayer.Types
  alias AshScylla.Identifier
  alias AshScylla.Search.Analyzer
  alias AshScylla.Search.Query.Parser
  alias AshScylla.Search.Storage

  @default_num_shards 16
  @max_fetch_concurrency 8

  @typedoc "Matched documents with their per-term scores."
  @type scored_results :: %{String.t() => [{String.t(), non_neg_integer()}]}

  @doc """
  Plans and executes a parsed query against the inverted index.

  Returns `{:ok, results}` where results maps each matching `post_id` to its
  `[{term, tf}]` contributions, or `{:error, reason}`.

  ## Options

    * `:num_shards` — number of shards used at indexing time (default: 16)
    * `:analyzer_opts` — options forwarded to the analyzer

  ## Errors

    * `{:error, :invalid_num_shards}` — `:num_shards` is less than 1
    * `{:error, :missing_positive_term}` — the query has no searchable
      positive terms (e.g. only stop words or only exclusions)
    * `{:error, reason}` — propagated from the repo lookup
  """
  @valid_fetch_strategies [:multi_partition, :fan_out]

  @spec plan(module(), String.t(), Parser.ast_node(), keyword()) ::
          {:ok, scored_results()} | {:error, term()}
  def plan(repo, keyspace, ast, opts \\ []) do
    num_shards = Keyword.get(opts, :num_shards, @default_num_shards)
    analyzer_opts = Keyword.get(opts, :analyzer_opts, [])
    strategy = Keyword.get(opts, :fetch_strategy, :multi_partition)

    cond do
      not (is_integer(num_shards) and num_shards >= 1) ->
        {:error, :invalid_num_shards}

      strategy not in @valid_fetch_strategies ->
        {:error, :invalid_fetch_strategy}

      true ->
        execute_ast(repo, keyspace, ast, num_shards, analyzer_opts, strategy)
    end
  end

  # The parser always returns a top-level %Group{}.

  defp execute_ast(
         repo,
         keyspace,
         %Parser.Group{terms: terms, op: :and},
         num_shards,
         analyzer_opts,
         strategy
       ) do
    execute_and_group(repo, keyspace, terms, num_shards, analyzer_opts, strategy)
  end

  defp execute_ast(
         repo,
         keyspace,
         %Parser.Group{terms: branches, op: :or},
         num_shards,
         analyzer_opts,
         strategy
       ) do
    branch_maps =
      parallel_map(branches, fn branch ->
        execute_branch(branch, repo, keyspace, num_shards, analyzer_opts, strategy)
      end)

    case collect_errors(branch_maps) do
      {:error, _} = error -> error
      branch_maps -> {:ok, union_maps(branch_maps)}
    end
  end

  defp execute_branch(
         %Parser.Group{terms: inner_terms, op: :and},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         strategy
       ) do
    execute_and_group(repo, keyspace, inner_terms, num_shards, analyzer_opts, strategy)
  end

  # Bare leaves inside OR groups are treated as one-term AND groups.
  defp execute_branch(leaf, repo, keyspace, num_shards, analyzer_opts, strategy) do
    execute_and_group(repo, keyspace, [leaf], num_shards, analyzer_opts, strategy)
  end

  # An AND group matches the intersection of its positive terms minus every
  # document matching an excluded (NOT / -prefixed) term.
  defp execute_and_group(repo, keyspace, terms, num_shards, analyzer_opts, strategy) do
    {positives, negatives} = Enum.split_with(terms, &(!match?(%Parser.NotExpr{}, &1)))
    negative_leaves = Enum.map(negatives, fn %Parser.NotExpr{term: leaf} -> leaf end)

    positive_maps =
      fetch_positive_maps(repo, keyspace, positives, num_shards, analyzer_opts, strategy)

    negative_maps =
      parallel_map(negative_leaves, fn leaf ->
        leaf_postings(leaf, repo, keyspace, num_shards, analyzer_opts, strategy)
      end)

    with {:ok, positive_maps} <- positive_maps,
         {:ok, negative_maps} <- unwrap(negative_maps) do
      # `nil` marks a neutral leaf (analyzed to zero terms, e.g. stop words):
      # it imposes no constraint. An empty map means real postings were found
      # to be empty and must still constrain the intersection.
      positive_maps = Enum.reject(positive_maps, &is_nil/1)

      case positive_maps do
        [] ->
          {:error, :missing_positive_term}

        maps ->
          included = intersect_maps(maps)

          excluded =
            negative_maps |> Enum.reject(&is_nil/1) |> Enum.flat_map(&Map.keys/1) |> MapSet.new()

          {:ok, Map.drop(included, MapSet.to_list(excluded))}
      end
    end
  end

  # ── Rarest-first candidate intersection ──────────────────────────────────
  #
  # With known document frequencies, AND-group positives are fetched
  # rarest-first: the rarest leaf fully, then remaining leaves restricted to
  # the surviving candidate IDs. Data fetched is proportional to the rarest
  # posting list rather than the sum of all of them. Missing/stale statistics
  # fall back to the unoptimized full fetch — results are always identical.

  @candidate_chunk_size 500

  # Document frequencies for the group's analyzed terms, or `:stats_unavailable`
  # when the repo cannot serve statistics (generic repos, missing table).
  # Only repos with `query_all/3` (the paging contract) carry stats lookups.
  defp fetch_doc_freqs(_repo, _keyspace, []), do: {:ok, %{}}

  defp fetch_doc_freqs(repo, keyspace, all_terms) do
    if function_exported?(repo, :query_all, 3) do
      case Storage.fetch_doc_freqs(repo, keyspace, all_terms) do
        {:ok, dfs} -> {:ok, dfs}
        {:error, _} -> :stats_unavailable
      end
    else
      :stats_unavailable
    end
  rescue
    _ -> :stats_unavailable
  end

  defp fetch_positive_maps(repo, keyspace, positives, num_shards, analyzer_opts, strategy) do
    analyses = Enum.map(positives, fn leaf -> {leaf, leaf_terms(leaf, analyzer_opts)} end)
    all_terms = analyses |> Enum.flat_map(fn {_leaf, terms} -> terms end) |> Enum.uniq()

    case fetch_doc_freqs(repo, keyspace, all_terms) do
      {:ok, dfs} ->
        fully_known? = fn {_leaf, terms} ->
          terms != [] and Enum.all?(terms, &Map.has_key?(dfs, &1))
        end

        if analyses != [] and Enum.all?(analyses, fully_known?) do
          analyses
          |> Enum.reject(fn {_leaf, terms} -> terms == [] end)
          |> Enum.sort_by(fn {_leaf, terms} ->
            Enum.sum(Enum.map(terms, &Map.fetch!(dfs, &1)))
          end)
          |> rarest_first(repo, keyspace, num_shards, strategy)
        else
          # Unknown/stale selectivity for any leaf: unoptimized full fetch.
          fetch_positive_leaves(repo, keyspace, positives, num_shards, analyzer_opts, strategy)
        end

      :stats_unavailable ->
        fetch_positive_leaves(repo, keyspace, positives, num_shards, analyzer_opts, strategy)
    end
  end

  # Fetches each positive leaf independently and concurrently (the
  # pre-optimization behavior, used when statistics are unavailable).
  defp fetch_positive_leaves(repo, keyspace, positives, num_shards, analyzer_opts, strategy) do
    maps =
      parallel_map(positives, fn leaf ->
        leaf_postings(leaf, repo, keyspace, num_shards, analyzer_opts, strategy)
      end)

    unwrap(maps)
  end

  # `analyses` is a non-empty list of `{leaf, analyzed_terms}` sorted by
  # selectivity (rarest first); all leaves are fully known. Returns
  # `{:ok, [map | nil]}` — one entry per leaf, `nil` for neutral leaves,
  # matching the unoptimized path's shape so the caller needs no changes.
  defp rarest_first(analyses, repo, keyspace, num_shards, strategy) do
    {neutrals, known} = Enum.split_with(analyses, fn {_leaf, terms} -> terms == [] end)

    case known do
      [] ->
        {:ok, Enum.map(neutrals, fn _ -> nil end)}

      [{_leaf, terms} | rest] ->
        case fetch_terms_intersect(terms, repo, keyspace, num_shards, strategy) do
          {:ok, nil} = neutral ->
            neutral

          {:ok, first_map} when map_size(first_map) == 0 ->
            # Rarest term matches nothing: the whole group is empty.
            {:ok, [%{}]}

          {:ok, first_map} ->
            candidates = Map.keys(first_map)

            case intersect_rest(rest, repo, keyspace, num_shards, strategy, candidates, []) do
              {:ok, {maps, _}} ->
                {:ok, Enum.map(neutrals, fn _ -> nil end) ++ [first_map | maps]}

              {:error, _} = error ->
                error
            end

          {:error, _} = error ->
            error
        end
    end
  end

  defp intersect_rest([], _repo, _keyspace, _num_shards, _strategy, candidates, maps),
    do: {:ok, {maps, candidates}}

  defp intersect_rest(
         [{_leaf, terms} | rest],
         repo,
         keyspace,
         num_shards,
         strategy,
         candidates,
         maps
       ) do
    case fetch_candidates_intersect(repo, keyspace, terms, num_shards, candidates) do
      {:ok, map} ->
        intersect_rest(rest, repo, keyspace, num_shards, strategy, Map.keys(map), [map | maps])

      {:error, _reason} ->
        # Candidate-restricted fetch failed (e.g. server rejected the query
        # shape): fall back to the leaf's unrestricted fetch.
        case fetch_terms_intersect(terms, repo, keyspace, num_shards, strategy) do
          {:ok, map} ->
            intersect_rest(rest, repo, keyspace, num_shards, strategy, Map.keys(map), [map | maps])

          {:error, _} = error ->
            error
        end
    end
  end

  # Fetches a leaf's postings restricted to candidate post IDs and intersects
  # the analyzed variants. Returns the intersected map (never nil — the empty
  # map constrains the group).
  defp fetch_candidates_intersect(_repo, _keyspace, [], _num_shards, _candidates), do: {:ok, %{}}

  defp fetch_candidates_intersect(repo, keyspace, terms, num_shards, candidates) do
    results =
      parallel_map(terms, fn term ->
        fetch_candidate_postings(repo, keyspace, term, num_shards, candidates)
      end)

    case collect_errors(results) do
      {:error, _} = error -> error
      maps -> {:ok, intersect_maps(maps)}
    end
  end

  # `candidates` are post_id strings (uuid literals). Fetched in chunks so the
  # CQL IN list stays bounded; executed as simple queries (the CQL shape varies
  # per chunk size, so no prepared-statement reuse).
  defp fetch_candidate_postings(repo, keyspace, term, num_shards, candidates) do
    ks = Identifier.quote_name(keyspace)
    table = Identifier.quote_name("search_post_terms")
    shards = Enum.join(Enum.to_list(0..(num_shards - 1)), ", ")

    results =
      candidates
      |> Enum.chunk_every(@candidate_chunk_size)
      |> Enum.map(fn chunk ->
        placeholders = Enum.map_join(chunk, ", ", fn _ -> "?" end)

        cql =
          "SELECT post_id, tf FROM #{ks}.#{table} " <>
            "WHERE term = ? AND shard IN (#{shards}) AND post_id IN (#{placeholders})"

        params = [term | Enum.map(chunk, &{"uuid", uuid_param(&1)})]

        case repo.query_all(cql, params, []) do
          {:ok, %{rows: rows}} -> {:ok, rows}
          {:error, reason} -> {:error, reason}
        end
      end)

    case collect_errors(results) do
      {:error, _} = error -> error
      rows -> {:ok, rows |> Enum.flat_map(& &1) |> rows_to_map(term)}
    end
  end

  # Xandra binds uuid params as 16-byte binaries.
  defp uuid_param(uuid) do
    case Types.uuid_string_to_binary(uuid) do
      {:ok, binary} -> binary
      :error -> uuid
    end
  end

  # A single word may analyze into several tokens (e.g. punctuation splits);
  # all variants must match, mirroring AND behaviour across variants.
  defp leaf_postings(leaf, repo, keyspace, num_shards, analyzer_opts, strategy) do
    leaf
    |> leaf_terms(analyzer_opts)
    |> Enum.uniq()
    |> fetch_terms_intersect(repo, keyspace, num_shards, strategy)
  end

  defp leaf_terms(%Parser.Term{word: word}, analyzer_opts) do
    Analyzer.analyze_query(word, analyzer_opts)
  end

  # The index stores no token positions, so phrases match documents containing
  # all of their analyzed words (unordered).
  defp leaf_terms(%Parser.Phrase{words: words}, analyzer_opts) do
    Enum.flat_map(words, &Analyzer.analyze_query(&1, analyzer_opts))
  end

  # An empty analysis (pure stop words) imposes no constraint.
  defp fetch_terms_intersect([], _repo, _keyspace, _num_shards, _strategy), do: {:ok, nil}

  defp fetch_terms_intersect(terms, repo, keyspace, num_shards, strategy) do
    results =
      parallel_map(terms, &fetch_term_postings(repo, keyspace, &1, num_shards, strategy))

    case collect_errors(results) do
      {:error, _} = error -> error
      maps -> {:ok, intersect_maps(maps)}
    end
  end

  # Dispatches to the configured fetch strategy. Both return identical results
  # for identical data — only the round-trip shape differs.
  defp fetch_term_postings(repo, keyspace, term, num_shards, :multi_partition) do
    fetch_term(repo, keyspace, term, num_shards)
  end

  defp fetch_term_postings(repo, keyspace, term, num_shards, :fan_out) do
    results =
      parallel_map(Enum.to_list(0..(num_shards - 1)), fn shard ->
        fetch_term_shard(repo, keyspace, term, shard)
      end)

    case collect_errors(results) do
      {:error, _} = error ->
        error

      maps ->
        {:ok,
         Enum.reduce(maps, %{}, fn map, acc ->
           Map.merge(acc, map, fn _post_id, _a, b -> b end)
         end)}
    end
  end

  # One round trip per analyzed term: `shard IN (...)` scans all shards in a
  # single multi-partition query, keeping results correct even when the shard
  # count differs from the one used at indexing time. Postings are stored at
  # document level, so each row is `[post_id, tf]`.
  #
  # The fetch CQL is constant per `(keyspace, num_shards)`, so it is executed
  # as a prepared statement (cached per repo via `PreparedStatementCache`)
  # whenever the repo supports preparation, with full page following. It
  # falls back to the unprepared `query_all/3` path (generic repos) or a
  # single-page query.
  defp fetch_term(repo, keyspace, term, num_shards) do
    cql = posting_fetch_cql(keyspace, num_shards)
    postings_map(repo, cql, [term], term)
  end

  # Fan-out strategy: one single-partition point query per shard. The CQL is
  # constant per keyspace (the shard is bound as a parameter), and each
  # shard's pages drain concurrently — so a hot term's posting list streams in
  # parallel instead of page-by-page.
  defp fetch_term_shard(repo, keyspace, term, shard) do
    cql = posting_shard_fetch_cql(keyspace)
    postings_map(repo, cql, [term, shard], term)
  end

  defp postings_map(repo, cql, params, term) do
    case prepared_fetch(repo, cql, params) do
      {:prepared, result} ->
        to_postings(result, term)

      :not_prepared ->
        result =
          if function_exported?(repo, :query_all, 3) do
            repo.query_all(cql, params, [])
          else
            repo.query(cql, params)
          end

        to_postings(normalize_result(result), term)
    end
  end

  defp to_postings({:ok, rows}, term), do: {:ok, rows_to_map(rows, term)}
  defp to_postings({:error, reason}, _term), do: {:error, reason}

  defp posting_fetch_cql(keyspace, num_shards) do
    ks = Identifier.quote_name(keyspace)
    table = Identifier.quote_name("search_post_terms")
    shards = Enum.join(Enum.to_list(0..(num_shards - 1)), ", ")

    "SELECT post_id, tf FROM #{ks}.#{table} WHERE term = ? AND shard IN (#{shards})"
  end

  defp posting_shard_fetch_cql(keyspace) do
    ks = Identifier.quote_name(keyspace)
    table = Identifier.quote_name("search_post_terms")

    "SELECT post_id, tf FROM #{ks}.#{table} WHERE term = ? AND shard = ?"
  end

  # Returns `{:prepared, result}` when the statement was executed as a
  # prepared statement (result is `{:ok, rows}` or `{:error, reason}`), or
  # `:not_prepared` when the repo/cache cannot prepare (caller falls back).
  defp prepared_fetch(repo, cql, params) do
    with true <- function_exported?(repo, :prepare, 2),
         true <- cache_running?(),
         {:ok, %Xandra.Prepared{} = stmt} <-
           AshScylla.PreparedStatementCache.prepare(repo, cql, []) do
      {:prepared, execute_prepared(repo, stmt, params, nil)}
    else
      _ -> :not_prepared
    end
  end

  defp cache_running? do
    Process.whereis(AshScylla.PreparedStatementCache) != nil
  rescue
    _ -> false
  end

  # Executes a prepared posting query and follows every result page using the
  # same statement, so continuation pages also skip server-side parsing.
  defp execute_prepared(repo, stmt, params, paging_state) do
    opts = if paging_state, do: [paging_state: paging_state], else: []

    case repo.query(stmt, params, opts) do
      {:ok, %Xandra.Page{content: content, paging_state: nil}} ->
        {:ok, List.wrap(content)}

      {:ok, %Xandra.Page{content: content, paging_state: next}} ->
        case execute_prepared(repo, stmt, params, next) do
          {:ok, rest_rows} -> {:ok, List.wrap(content) ++ rest_rows}
          {:error, _} = error -> error
        end

      {:ok, %{rows: rows}} ->
        {:ok, rows}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_result({:ok, %{rows: rows}}), do: {:ok, rows}
  defp normalize_result({:ok, %Xandra.Page{content: content}}), do: {:ok, List.wrap(content)}
  defp normalize_result({:error, reason}), do: {:error, reason}

  defp rows_to_map(rows, term) do
    Enum.reduce(rows, %{}, fn
      [post_id, tf], acc ->
        Map.put(acc, to_string(post_id), [{term, tf}])

      _, acc ->
        acc
    end)
  end

  # Intersection on post_id; per-post term scores are merged by summing
  # duplicate terms. Driven from the smallest map so cost scales with the
  # rarest term rather than allocating key sets of every posting list.
  defp intersect_maps([]), do: %{}

  defp intersect_maps(maps) do
    [smallest | rest] = Enum.sort_by(maps, &map_size/1)

    smallest
    |> Enum.filter(fn {post_id, _scores} ->
      Enum.all?(rest, &Map.has_key?(&1, post_id))
    end)
    |> Map.new(fn {post_id, scores} ->
      {post_id, merge_scores([scores | Enum.map(rest, &Map.fetch!(&1, post_id))])}
    end)
  end

  defp union_maps([]), do: %{}
  defp union_maps([single]), do: single

  defp union_maps(maps) do
    Enum.reduce(maps, %{}, fn map, acc ->
      Map.merge(acc, map, fn _post_id, scores_a, scores_b ->
        merge_scores([scores_a, scores_b])
      end)
    end)
  end

  defp merge_scores(score_lists) do
    score_lists
    |> Enum.reduce(%{}, fn scores, acc ->
      Enum.reduce(scores, acc, fn {term, tf}, m -> Map.update(m, term, tf, &(&1 + tf)) end)
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  # ── Concurrency helpers ──────────────────────────────────────────────────

  # Independent lookups run concurrently so multi-term query latency tracks
  # the slowest posting list rather than the sum of all of them. Single items
  # run inline — spawning a task costs more than the lookup itself.
  defp parallel_map([], _fun), do: []
  defp parallel_map([item], fun), do: [fun.(item)]

  defp parallel_map(items, fun) do
    items
    |> Task.async_stream(fun, max_concurrency: @max_fetch_concurrency, ordered: true)
    |> Enum.map(fn
      {:ok, value} -> value
      {:exit, reason} -> {:error, reason}
    end)
  end

  defp unwrap(results) do
    case collect_errors(results) do
      {:error, _} = error -> error
      values -> {:ok, values}
    end
  end

  defp collect_errors(results) do
    Enum.find(results, &match?({:error, _}, &1)) ||
      Enum.map(results, fn {:ok, value} -> value end)
  end
end
