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
    * Groups nest: `(elixir OR erlang) AND beam` evaluates the parenthesized
      group as one operand, and `NOT`/`-` may negate a phrase or a group
    * Phrases (`"phoenix framework"`) — the analyzed words are matched
      adjacently and in order: the planner intersects the synthetic bigram
      postings of adjacent token pairs (written by the indexer per field), plus
      the words themselves for scoring. A phrase whose words analyze to a
      single token degrades to a plain term match.
    * Prefix terms (`elix*`) — the analyzed prefix is expanded against the
      vocabulary (document-statistics scope `"term"`, bounded by
      `:prefix_expansion_limit`); the expanded terms are fetched as an OR
      union. Exceeding the cap fails with
      `{:error, {:prefix_expansion_limit, prefix, limit}}` rather than
      returning partial results.
    * Field-scoped terms/phrases (`title:elixir`) — fetched from
      `search_post_field_terms`, so only that field's postings are read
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
  @default_prefix_expansion_limit 128

  @typedoc "Matched documents with their per-term scores."
  @type scored_results :: %{String.t() => [{String.t(), non_neg_integer()}]}

  @doc """
  Plans and executes a parsed query against the inverted index.

  Returns `{:ok, results}` where results maps each matching `post_id` to its
  `[{term, tf}]` contributions, or `{:error, reason}`.

  ## Options

    * `:num_shards` — number of shards used at indexing time (default: 16)
    * `:analyzer_opts` — options forwarded to the analyzer
    * `:fetch_strategy` — `:multi_partition` (default) or `:fan_out`
    * `:prefix_expansion_limit` — maximum vocabulary terms a prefix may expand
      to (default: 128)
    * `:field_weights` — `%{field => weight}`; a field's term frequencies are
      multiplied by its weight when scoring (default: every field is 1.0).
      Per-field postings are only fetched for fields whose weight differs
      from 1.0.

  ## Errors

    * `{:error, :invalid_num_shards}` — `:num_shards` is less than 1
    * `{:error, :invalid_fetch_strategy}` — unknown `:fetch_strategy`
    * `{:error, :invalid_prefix_expansion_limit}` — non-positive limit
    * `{:error, :missing_positive_term}` — the query has no searchable
      positive terms (e.g. only stop words or only exclusions)
    * `{:error, {:prefix_expansion_limit, prefix, limit}}` — the prefix
      matches more vocabulary terms than the cap allows
    * `{:error, reason}` — propagated from the repo lookup
  """
  @valid_fetch_strategies [:multi_partition, :fan_out]

  @spec plan(module(), String.t(), Parser.ast_node(), keyword()) ::
          {:ok, scored_results()} | {:error, term()}
  def plan(repo, keyspace, ast, opts \\ []) do
    num_shards = Keyword.get(opts, :num_shards, @default_num_shards)
    analyzer_opts = Keyword.get(opts, :analyzer_opts, [])
    strategy = Keyword.get(opts, :fetch_strategy, :multi_partition)

    prefix_limit =
      Keyword.get(opts, :prefix_expansion_limit, @default_prefix_expansion_limit)

    weights = normalize_weights(Keyword.get(opts, :field_weights, %{}))

    cond do
      not (is_integer(num_shards) and num_shards >= 1) ->
        {:error, :invalid_num_shards}

      strategy not in @valid_fetch_strategies ->
        {:error, :invalid_fetch_strategy}

      not (is_integer(prefix_limit) and prefix_limit >= 1) ->
        {:error, :invalid_prefix_expansion_limit}

      true ->
        execute_ast(
          repo,
          keyspace,
          ast,
          num_shards,
          analyzer_opts,
          strategy,
          prefix_limit,
          weights
        )
    end
  end

  # Only fields whose weight deviates from 1.0 need per-field fetches: the
  # document-level total already contains their contribution once.
  defp normalize_weights(weights) when is_map(weights) do
    weights
    |> Enum.map(fn {field, weight} -> {to_string(field), weight} end)
    |> Enum.reject(fn {_field, weight} -> weight == 1 end)
    |> Map.new()
  end

  defp normalize_weights(_weights), do: %{}

  # ── AST execution ────────────────────────────────────────────────────────

  defp execute_ast(
         repo,
         keyspace,
         %Parser.Group{terms: terms, op: :and},
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    execute_and_group(
      repo,
      keyspace,
      terms,
      num_shards,
      analyzer_opts,
      strategy,
      prefix_limit,
      weights
    )
  end

  defp execute_ast(
         repo,
         keyspace,
         %Parser.Group{terms: branches, op: :or},
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    branch_maps =
      parallel_map(branches, fn branch ->
        execute_branch(
          branch,
          repo,
          keyspace,
          num_shards,
          analyzer_opts,
          strategy,
          prefix_limit,
          weights
        )
      end)

    case collect_errors(branch_maps) do
      {:error, _} = error -> error
      branch_maps -> {:ok, union_maps(branch_maps)}
    end
  end

  # Any other node (a leaf outside a group) executes directly.
  defp execute_ast(
         repo,
         keyspace,
         leaf,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    leaf_postings(
      leaf,
      repo,
      keyspace,
      num_shards,
      analyzer_opts,
      strategy,
      prefix_limit,
      weights
    )
  end

  defp execute_branch(
         %Parser.Group{terms: inner_terms, op: :and},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    execute_and_group(
      repo,
      keyspace,
      inner_terms,
      num_shards,
      analyzer_opts,
      strategy,
      prefix_limit,
      weights
    )
  end

  # Bare leaves inside OR groups are treated as one-term AND groups.
  defp execute_branch(
         leaf,
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    execute_and_group(
      repo,
      keyspace,
      [leaf],
      num_shards,
      analyzer_opts,
      strategy,
      prefix_limit,
      weights
    )
  end

  # An AND group matches the intersection of its positive terms minus every
  # document matching an excluded (NOT / -prefixed) term.
  defp execute_and_group(
         repo,
         keyspace,
         terms,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    {positives, negatives} = Enum.split_with(terms, &(!match?(%Parser.NotExpr{}, &1)))
    negative_leaves = Enum.map(negatives, fn %Parser.NotExpr{term: leaf} -> leaf end)

    positive_maps =
      fetch_positive_maps(
        repo,
        keyspace,
        positives,
        num_shards,
        analyzer_opts,
        strategy,
        prefix_limit,
        weights
      )

    negative_maps =
      parallel_map(negative_leaves, fn leaf ->
        leaf_postings(
          leaf,
          repo,
          keyspace,
          num_shards,
          analyzer_opts,
          strategy,
          prefix_limit,
          weights
        )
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

  # ── Leaf resolution ──────────────────────────────────────────────────────

  defp leaf_postings(
         %Parser.Term{word: word},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         strategy,
         _prefix_limit,
         weights
       ) do
    terms = word |> Analyzer.analyze_query(analyzer_opts) |> Enum.uniq()

    with {:ok, map} <- fetch_terms_intersect(terms, repo, keyspace, num_shards, strategy),
         {:ok, weighted} <- weight_map(map, terms, weights, repo, keyspace, num_shards) do
      {:ok, weighted}
    end
  end

  defp leaf_postings(
         %Parser.Phrase{words: words},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         strategy,
         _prefix_limit,
         weights
       ) do
    terms = phrase_terms(words, analyzer_opts)

    with {:ok, map} <- fetch_terms_intersect(terms, repo, keyspace, num_shards, strategy),
         {:ok, weighted} <- weight_map(map, terms, weights, repo, keyspace, num_shards) do
      {:ok, weighted}
    end
  end

  defp leaf_postings(
         %Parser.Prefix{word: word},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    case analyze_prefix(word, analyzer_opts) do
      nil ->
        {:ok, nil}

      prefix ->
        case expand_prefix(repo, keyspace, prefix, prefix_limit) do
          {:ok, []} ->
            {:ok, %{}}

          {:ok, terms} ->
            with {:ok, map} <- fetch_terms_union(terms, repo, keyspace, num_shards, strategy),
                 {:ok, weighted} <- weight_map(map, terms, weights, repo, keyspace, num_shards) do
              {:ok, weighted}
            end

          {:error, _} = error ->
            error
        end
    end
  end

  defp leaf_postings(
         %Parser.FieldScoped{field: field, node: %Parser.Group{} = group},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    group
    |> scope_ast(field)
    |> leaf_postings(
      repo,
      keyspace,
      num_shards,
      analyzer_opts,
      strategy,
      prefix_limit,
      weights
    )
  end

  defp leaf_postings(
         %Parser.FieldScoped{field: field, node: node},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         _strategy,
         prefix_limit,
         weights
       ) do
    field_leaf_postings(
      field,
      node,
      repo,
      keyspace,
      num_shards,
      analyzer_opts,
      prefix_limit,
      weights
    )
  end

  defp leaf_postings(
         %Parser.Group{} = group,
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    execute_ast(
      repo,
      keyspace,
      group,
      num_shards,
      analyzer_opts,
      strategy,
      prefix_limit,
      weights
    )
  end

  # ── Phrase terms ────────────────────────────────────────────────────────
  #
  # A phrase analyzes to an ordered token sequence. Intersecting the tokens
  # matches all words; intersecting the adjacent-pair bigrams additionally
  # requires them to be adjacent and in order. Both are fetched so the result
  # carries unigram scores for ranking and bigram frequencies for the phrase
  # contribution.

  defp phrase_terms(words, analyzer_opts) do
    tokens = Enum.flat_map(words, &Analyzer.analyze_with_positions(&1, analyzer_opts))
    Enum.uniq(tokens ++ Storage.bigrams(tokens))
  end

  # ── Field-scoped leaves ─────────────────────────────────────────────────

  defp field_leaf_postings(
         field,
         %Parser.Term{word: word},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         _prefix_limit,
         weights
       ) do
    terms = word |> Analyzer.analyze_query(analyzer_opts) |> Enum.uniq()

    with {:ok, map} <- fetch_field_terms_intersect(terms, field, repo, keyspace, num_shards) do
      {:ok, apply_scope_weight(map, field, weights)}
    end
  end

  defp field_leaf_postings(
         field,
         %Parser.Phrase{words: words},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         _prefix_limit,
         weights
       ) do
    terms = phrase_terms(words, analyzer_opts)

    with {:ok, map} <- fetch_field_terms_intersect(terms, field, repo, keyspace, num_shards) do
      {:ok, apply_scope_weight(map, field, weights)}
    end
  end

  defp field_leaf_postings(
         field,
         %Parser.Prefix{word: word},
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         prefix_limit,
         weights
       ) do
    case analyze_prefix(word, analyzer_opts) do
      nil ->
        {:ok, nil}

      prefix ->
        case expand_prefix(repo, keyspace, prefix, prefix_limit) do
          {:ok, []} ->
            {:ok, %{}}

          {:ok, terms} ->
            with {:ok, map} <- fetch_field_terms_union(terms, field, repo, keyspace, num_shards) do
              {:ok, apply_scope_weight(map, field, weights)}
            end

          {:error, _} = error ->
            error
        end
    end
  end

  # A nested scope keeps its innermost field.
  defp field_leaf_postings(
         _field,
         %Parser.FieldScoped{} = node,
         repo,
         keyspace,
         num_shards,
         analyzer_opts,
         prefix_limit,
         weights
       ) do
    leaf_postings(
      node,
      repo,
      keyspace,
      num_shards,
      analyzer_opts,
      :multi_partition,
      prefix_limit,
      weights
    )
  end

  # A scoped fetch already returns that field's tf, so weighting it is a
  # plain multiplication by the field's weight.
  defp apply_scope_weight(nil, _field, _weights), do: nil

  defp apply_scope_weight(map, field, weights) do
    case Map.get(weights, field, 1) do
      1 ->
        map

      weight ->
        Map.new(map, fn {post_id, scores} ->
          {post_id, Enum.map(scores, fn {term, tf} -> {term, tf * weight} end)}
        end)
    end
  end

  # Adjusts document-level term frequencies for field weights.
  #
  # The fetched tf is the total across fields: tf = Σ_f tf_f. The weighted
  # score is Σ_f w_f · tf_f = tf + Σ_{w_f ≠ 1} (w_f − 1) · tf_f, so only the
  # deviating fields' per-field postings are fetched (and none when every
  # weight is 1.0, leaving the default path byte-for-byte unchanged).
  defp weight_map(nil, _terms, _weights, _repo, _keyspace, _num_shards), do: {:ok, nil}

  defp weight_map(map, _terms, weights, _repo, _keyspace, _num_shards) when weights == %{},
    do: {:ok, map}

  defp weight_map(map, terms, weights, repo, keyspace, num_shards) do
    work = for field <- Map.keys(weights), term <- terms, do: {field, term}

    results =
      parallel_map(work, fn {field, term} ->
        {field, term, fetch_field_term(repo, keyspace, field, term, num_shards)}
      end)

    case collect_errors(Enum.map(results, fn {_field, _term, result} -> result end)) do
      {:error, _} = error ->
        error

      _ok ->
        field_tfs =
          Map.new(results, fn {field, term, {:ok, postings}} ->
            tfs = Map.new(postings, fn {post_id, [{_term, tf}]} -> {post_id, tf} end)
            {{field, term}, tfs}
          end)

        {:ok,
         Map.new(map, fn {post_id, scores} ->
           {post_id,
            Enum.map(scores, fn {term, tf} ->
              extra =
                Enum.reduce(weights, 0, fn {field, weight}, acc ->
                  field_tf = Map.get(Map.get(field_tfs, {field, term}, %{}), post_id, 0)
                  acc + (weight - 1) * field_tf
                end)

              {term, tf + extra}
            end)}
         end)}
    end
  end

  # Applies a field scope to every leaf of a group (including negated ones).
  defp scope_ast(%Parser.Group{terms: terms, op: op}, field) do
    %Parser.Group{terms: Enum.map(terms, &scope_ast(&1, field)), op: op}
  end

  defp scope_ast(%Parser.NotExpr{term: node}, field) do
    %Parser.NotExpr{term: scope_ast(node, field)}
  end

  defp scope_ast(%Parser.FieldScoped{} = node, _field), do: node
  defp scope_ast(node, field), do: %Parser.FieldScoped{field: field, node: node}

  # ── Prefix expansion ───────────────────────────────────────────────────

  # The prefix goes through the same analysis as query terms; the last
  # analyzed unit is the expansion prefix (multi-token analysis only happens
  # for scripts like CJK).
  defp analyze_prefix(word, analyzer_opts) do
    case Analyzer.analyze_query(word, analyzer_opts) do
      [] -> nil
      terms -> List.last(terms)
    end
  end

  # Vocabulary enumeration over the statistics table's "term" scope: a
  # bounded clustering-key range read, `LIMIT cap + 1`, proves overflow
  # without scanning the whole vocabulary.
  defp expand_prefix(repo, keyspace, prefix, limit) do
    ks = Identifier.quote_name(keyspace)
    table = Identifier.quote_name("search_doc_stats")
    upper = prefix_upper_bound(prefix)

    {range, params} =
      if upper do
        {"key >= ? AND key < ?", [prefix, upper]}
      else
        {"key >= ?", [prefix]}
      end

    cql =
      "SELECT key FROM #{ks}.#{table} WHERE scope = ? AND #{range} LIMIT #{limit + 1}"

    result =
      if function_exported?(repo, :query_all, 3) do
        repo.query_all(cql, ["term" | params], [])
      else
        repo.query(cql, ["term" | params])
      end

    with {:ok, rows} <- normalize_result(result) do
      keys = Enum.map(rows, fn [key] -> key end)

      if length(keys) > limit do
        {:error, {:prefix_expansion_limit, prefix, limit}}
      else
        {:ok, keys}
      end
    end
  end

  # Smallest string greater than every string starting with `prefix`:
  # increment the last code point (with carry). `nil` when no bound exists
  # (every code point is already maximal).
  defp prefix_upper_bound(prefix) do
    prefix
    |> String.graphemes()
    |> Enum.reverse()
    |> bump_last()
    |> case do
      nil -> nil
      chars -> Enum.join(chars)
    end
  end

  defp bump_last([]), do: nil

  defp bump_last([<<cp::utf8>> | rest]) when cp < 0x10FFFF,
    do: Enum.reverse([<<cp + 1::utf8>> | rest])

  defp bump_last([_max | rest]), do: bump_last(rest)

  # ── Rarest-first candidate intersection ──────────────────────────────────
  #
  # With known document frequencies, AND-group positives are fetched
  # rarest-first: the rarest leaf fully, then remaining leaves restricted to
  # the surviving candidate IDs. Data fetched is proportional to the rarest
  # posting list rather than the sum of all of them. Missing/stale statistics
  # fall back to the unoptimized full fetch — results are always identical.
  #
  # Only plain terms qualify: phrase/prefix/field/group leaves have no single
  # analyzed-term list whose intersection equals their result.

  @candidate_chunk_size 500

  defp fetch_positive_maps(
         repo,
         keyspace,
         positives,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    fallback = fn ->
      fetch_positive_leaves(
        repo,
        keyspace,
        positives,
        num_shards,
        analyzer_opts,
        strategy,
        prefix_limit,
        weights
      )
    end

    # The rarest-first path fetches raw term postings, bypassing leaf
    # weighting, so it only applies when no field weight is in play.
    if weights == %{} and Enum.all?(positives, &match?(%Parser.Term{}, &1)) do
      fetch_rarest_first_or_fallback(
        repo,
        keyspace,
        positives,
        num_shards,
        analyzer_opts,
        strategy,
        fallback
      )
    else
      fallback.()
    end
  end

  defp fetch_rarest_first_or_fallback(
         repo,
         keyspace,
         positives,
         num_shards,
         analyzer_opts,
         strategy,
         fallback
       ) do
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
          fallback.()
        end

      :stats_unavailable ->
        fallback.()
    end
  end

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

  # Fetches each positive leaf independently and concurrently (the
  # pre-optimization behavior, used when statistics are unavailable).
  defp fetch_positive_leaves(
         repo,
         keyspace,
         positives,
         num_shards,
         analyzer_opts,
         strategy,
         prefix_limit,
         weights
       ) do
    maps =
      parallel_map(positives, fn leaf ->
        leaf_postings(
          leaf,
          repo,
          keyspace,
          num_shards,
          analyzer_opts,
          strategy,
          prefix_limit,
          weights
        )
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
    chunks = Enum.chunk_every(candidates, @candidate_chunk_size)

    work =
      for term <- terms, chunk <- chunks do
        {term, chunk}
      end

    results =
      parallel_map(work, fn {term, chunk} ->
        {term, query_candidate_chunk(repo, keyspace, term, num_shards, chunk)}
      end)

    case collect_errors(Enum.map(results, fn {_term, result} -> result end)) do
      {:error, _} = error ->
        error

      _ok ->
        maps =
          results
          |> Enum.group_by(fn {term, _result} -> term end, fn {_term, {:ok, rows}} -> rows end)
          |> Enum.map(fn {term, rows_lists} ->
            rows = Enum.flat_map(rows_lists, & &1)
            rows_to_map(rows, term)
          end)

        {:ok, intersect_maps(maps)}
    end
  end

  # `candidates` are post_id strings (uuid literals). Fetched in chunks so the
  # CQL IN list stays bounded; each chunk runs as a simple query (the CQL shape
  # varies per chunk size, so no prepared-statement reuse). All chunks across
  # all terms share one bounded-concurrency batch.
  defp query_candidate_chunk(repo, keyspace, term, num_shards, chunk) do
    ks = Identifier.quote_name(keyspace)
    table = Identifier.quote_name("search_post_terms")
    shards = Enum.join(Enum.to_list(0..(num_shards - 1)), ", ")
    placeholders = Enum.map_join(chunk, ", ", fn _ -> "?" end)

    cql =
      "SELECT post_id, tf FROM #{ks}.#{table} " <>
        "WHERE term = ? AND shard IN (#{shards}) AND post_id IN (#{placeholders})"

    params = [term | Enum.map(chunk, &{"uuid", uuid_param(&1)})]

    case repo.query_all(cql, params, []) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
    end
  end

  # Xandra binds uuid params as 16-byte binaries.
  defp uuid_param(uuid) do
    case Types.uuid_string_to_binary(uuid) do
      {:ok, binary} -> binary
      :error -> uuid
    end
  end

  defp leaf_terms(%Parser.Term{word: word}, analyzer_opts) do
    Analyzer.analyze_query(word, analyzer_opts)
  end

  # ── Posting fetchers ────────────────────────────────────────────────────

  defp fetch_terms_intersect([], _repo, _keyspace, _num_shards, _strategy), do: {:ok, nil}

  defp fetch_terms_intersect(terms, repo, keyspace, num_shards, strategy) do
    results =
      parallel_map(terms, &fetch_term_postings(repo, keyspace, &1, num_shards, strategy))

    case collect_errors(results) do
      {:error, _} = error -> error
      maps -> {:ok, intersect_maps(maps)}
    end
  end

  defp fetch_terms_union(terms, repo, keyspace, num_shards, strategy) do
    results =
      parallel_map(terms, &fetch_term_postings(repo, keyspace, &1, num_shards, strategy))

    case collect_errors(results) do
      {:error, _} = error -> error
      maps -> {:ok, union_maps(maps)}
    end
  end

  defp fetch_field_terms_intersect([], _field, _repo, _keyspace, _num_shards), do: {:ok, nil}

  defp fetch_field_terms_intersect(terms, field, repo, keyspace, num_shards) do
    results =
      parallel_map(terms, &fetch_field_term(repo, keyspace, field, &1, num_shards))

    case collect_errors(results) do
      {:error, _} = error -> error
      maps -> {:ok, intersect_maps(maps)}
    end
  end

  defp fetch_field_terms_union(terms, field, repo, keyspace, num_shards) do
    results =
      parallel_map(terms, &fetch_field_term(repo, keyspace, field, &1, num_shards))

    case collect_errors(results) do
      {:error, _} = error -> error
      maps -> {:ok, union_maps(maps)}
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

  # Field-scoped fetch: only the scoped field's postings are read.
  defp fetch_field_term(repo, keyspace, field, term, num_shards) do
    cql = field_fetch_cql(keyspace, num_shards)
    postings_map(repo, cql, [field, term], term)
  end

  # Fan-out strategy: one single-partition point query per shard. The CQL is
  # constant per keyspace (the shard is bound as a parameter), and each
  # shard's pages drain concurrently — so a hot term's posting list streams in
  # parallel instead of page-by-page.
  defp fetch_term_shard(repo, keyspace, term, shard) do
    cql = posting_shard_fetch_cql(keyspace)
    # `shard` is a smallint column. Prepared execution knows that from the
    # statement metadata, but the unprepared fallback has no column metadata
    # and would encode the integer as a 4-byte int, so the type is stated
    # explicitly (Xandra accepts the typed form on both paths).
    postings_map(repo, cql, [term, {"smallint", shard}], term)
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

  defp field_fetch_cql(keyspace, num_shards) do
    ks = Identifier.quote_name(keyspace)
    table = Identifier.quote_name("search_post_field_terms")
    shards = Enum.join(Enum.to_list(0..(num_shards - 1)), ", ")

    "SELECT post_id, tf FROM #{ks}.#{table} " <>
      "WHERE field = ? AND term = ? AND shard IN (#{shards})"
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
  # Pages are accumulated in reverse and flipped once, so no accumulated prefix
  # is re-concatenated per page.
  defp execute_prepared(repo, stmt, params, paging_state) do
    execute_prepared(repo, stmt, params, paging_state, [])
  end

  defp execute_prepared(repo, stmt, params, paging_state, acc) do
    opts = if paging_state, do: [paging_state: paging_state], else: []

    case repo.query(stmt, params, opts) do
      {:ok, %Xandra.Page{content: content, paging_state: nil}} ->
        {:ok, Enum.reverse(Enum.reverse(List.wrap(content), acc))}

      {:ok, %Xandra.Page{content: content, paging_state: next}} ->
        execute_prepared(repo, stmt, params, next, Enum.reverse(List.wrap(content), acc))

      {:ok, %{rows: rows}} ->
        {:ok, Enum.reverse(Enum.reverse(rows, acc))}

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
