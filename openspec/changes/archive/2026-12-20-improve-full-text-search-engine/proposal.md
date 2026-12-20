# Proposal

## Why

The full-text search engine works, but its behavior is capped by four structural limits: phrase queries are unordered AND-matches because the index stores no token order; ranking sums term frequencies across fields with equal weight, so a title match counts the same as a body mention; the query language has no prefix, field-scoped, or grouped expressions; and the analyzer's normalization/tokenization (no diacritic folding, weak CJK and apostrophe handling, simplified stemming) loses matches users would expect. These are the gaps users hit first when moving from toy examples to real corpora.

## What Changes

- **True phrase search**: indexed postings gain adjacency information so `"phoenix framework"` matches only documents where the words occur adjacently, in order (within the same field). **BREAKING**: phrase semantics change from unordered AND to ordered adjacency; existing indexes must be rebuilt to populate the new postings.
- **Field-weighted relevance**: callers can weight fields (e.g. title ×3) at index/search time; defaults preserve current equal-weight behavior. BM25/TF-IDF continue to use stored document statistics end-to-end.
- **Richer query language**: prefix terms (`elix*`), field-scoped terms and phrases (`title:elixir`, `title:"web framework"`), and parenthesized grouping with `NOT` applied to phrases/groups.
- **Analyzer upgrade**: diacritic-insensitive normalization applied identically at index and query time, token rules for apostrophes/hyphenated words/numbers, CJK bigram tokenization, and fuller Porter stemming conformance. **BREAKING** for existing indexes: analyzed terms change, so documents must be reindexed.
- **Performance work**: phrase and prefix fetches use the existing bounded-concurrency, prepared-statement planner machinery; prefix expansion is bounded; benchmarks cover the new paths and guard the existing planner scenarios against regression.

## Capabilities

### New Capabilities
- `text-analysis`: the analyzer pipeline contract — tokenization (including CJK), normalization/diacritic folding, stop words, and stemming, applied identically at index and query time.
- `search-query-language`: the query syntax contract — terms, prefix terms, phrases, field scoping, boolean operators, grouping, and negation.
- `search-relevance`: scoring contract — strategy selection, field weighting, phrase contribution, and use of stored document statistics.

### Modified Capabilities
- `search-query-latency`: posting fetches gain phrase (adjacency) and prefix-expansion fetch paths, still bounded-concurrency and result-complete.
- `search-migrations`: generated search migration emits the revised index schema; existing keyspaces get a documented rebuild path.

## Impact

- **Code**: `lib/ash_scylla/search/` (analyzer/*, indexer/*, query/parser.ex, query/planner.ex, query/ranking.ex, storage.ex, doc_stats.ex), `lib/ash_scylla/search.ex` public API (new options for field weights; no signature removals), `lib/ash_scylla/migration_generator.ex` search-table DDL list.
- **Schema**: search index tables change (adjacency postings and per-field term data). `AshScylla.Search.create_tables/2` and generated migrations emit the new schema; previously created tables are not silently altered — operators rebuild/reindex (documented in guides).
- **Compatibility**: public function signatures and result shapes stay the same. Behavior changes are confined to phrase matching, analyzer output, and ranking when field weights are supplied. Default (no field weights) ranking order is preserved for non-phrase queries over reindexed data, modulo analyzer term changes.
- **Tests/benchmarks**: new unit/integration coverage for analyzer, parser, planner fetch paths, and ranking; existing Benchee search scenarios re-run for regression comparison.
