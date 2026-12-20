# Design

## Context

Current state (see proposal.md for motivation):

- Storage: `search_post_terms` holds document-level postings `(term, shard, post_id, tf)` summed across fields; `search_post_fields` holds per-field term→tf maps used only for diff-based updates; `search_doc_stats` holds counter rows (`total_docs`, per-term df, per-doc length). The analyzer (`Tokenizer → Normalizer → StopWords → Stemmer`) returns only unordered term frequencies — token order and per-field frequencies are discarded before indexing.
- Query: parser produces flat AND/OR/NOT groups (no parentheses, no prefix or field syntax); planner fetches doc-level postings with bounded concurrency, prepared statements, and rarest-first candidate intersection (previous change); ranking already consumes stored statistics via `AshScylla.Search`.
- Constraints: public signatures and result shapes must stay stable; the planner's bounded-concurrency and completeness guarantees are spec'd and must extend to every new fetch path; search schemas ship in two places that must agree (`Storage.create_*_cql/1` and `MigrationGenerator`'s `@search_tables`).

## Goals / Non-Goals

**Goals:**

- Adjacency-correct phrase matching and field-scoped queries, backed by new postings, without slowing or complicating the existing unscoped fetch path.
- Field-weighted ranking that is a no-op (identical scores and cost) when no weights are supplied.
- Analyzer upgrades (diacritic folding, CJK bigrams, fuller Porter) applied identically at index and query time.

**Non-Goals:**

- Fuzzy/edit-distance matching, autocomplete/suggestion APIs, highlighting/snippets.
- Cross-field phrases, in-place schema migration of existing tables, stemming for non-English languages.
- Changing the default ranking strategy or the planner's existing fetch strategies.

## Decisions

### Phrase adjacency via bigram postings

The indexer additionally emits a synthetic bigram term for each adjacent pair in a field's analyzed token sequence, stored in the same `search_post_terms` table (the unit-separator character joins the two words; the analyzer can never produce it). A phrase query analyzes to words w1…wn and fetches the n−1 bigram postings, intersected through the existing candidate-intersection machinery.

Why bigrams over storing positions: positions need a schema change to posting rows plus per-candidate verification fetches at query time; bigrams reuse the current table, sharding, prepared statements, and planner paths, and a phrase fetch becomes ordinary restricted posting fetches. Cost: one extra posting row per adjacent pair at index time, and bigrams are not entered into `search_doc_stats` (they are not vocabulary terms for prefix expansion or df).

### Per-field postings table for scoping and weights

Add `search_post_field_terms (field, term, shard, post_id, tf)`, written by the builder/updater/deleter in the same batches as document-level postings (bigram terms included, per field). It serves two consumers the document-level table cannot: field-scoped terms/phrases (fetch only that field's postings) and field-weighted scoring (planner fetches per-field tf for query terms only when weights deviate from 1.0 or scoping is present; otherwise the existing doc-level path runs unchanged).

Alternatives considered: deriving scoped/weighted results from `search_post_fields` maps — rejected because it requires reading every candidate document's full field maps and cannot answer a scoped term query over the whole index. Folding field into the primary postings key — rejected because unscoped fetches would fan out over all fields and lose the document-level fast path.

### Prefix expansion via the statistics lexicon

Vocabulary enumeration reuses `search_doc_stats` scope `"term"`: a clustering-key range read (`key >= prefix AND key < prefix_upper_bound`, `LIMIT cap + 1`) returns matching terms; `cap + 1` rows proves overflow without scanning the vocabulary. Default cap is a named constant (128) overridable via a search option; overflow returns `{:error, {:prefix_expansion_limit, prefix, limit}}`. Expanded terms are fetched as an OR union through the existing bounded-concurrency fetches. The `"term"` scope is a single partition — accepted for now (bounded read), noted as a risk.

### Analyzer: order-preserving core, compatible surface

`Analyzer.analyze_with_positions/2` becomes the core pipeline returning the ordered, analyzed token sequence (post stop-word removal and stemming, with frequencies derivable from it); `analyze/2` is reimplemented on top so its output shape is unchanged. Changes inside the pipeline:

- Normalizer: NFKD decomposition, strip combining marks (`\p{Mn}`), recompose NFC — folding diacritics identically for index and query.
- Tokenizer: internal apostrophes join a token (normalizer removes them, so `don't` ↔ `dont` consistently); hyphens still split; CJK runs (Han/Hiragana/Katakana/Hangul ranges) emit unigrams plus overlapping bigrams; numbers retained.
- Stemmer: complete the missing Porter measure conditions and the standard step 2/3/4 suffix tables, validated against reference Porter examples.
- Bigrams for phrase indexing are generated from this ordered sequence by the indexer, not the analyzer, keeping `analyze/2` output free of synthetic terms.

### Parser and planner AST extensions

Parser becomes a small recursive-descent parser over the existing token stream: parentheses build nested groups, precedence is NOT > AND > OR, `-`/`NOT` accept terms, phrases, and groups, `field:` prefixes a term or phrase, and a trailing `*` makes a prefix term. Dangling-operator tolerance is preserved. New AST nodes (`Prefix`, `FieldScoped`) are resolved by the planner into the fetch paths above; the boolean engine operates on resolved posting sets as today, so its semantics do not change.

### Phrase scoring

Phrase documents are already restricted to adjacency matches by the bigram fetch. For scoring, each matched bigram contributes a bonus proportional to its tf scaled by the average IDF of its constituent terms (bigrams have no df in stats). When weights are supplied, bigram tf is taken per-field and weighted like unigrams. This keeps phrase ordering testable without inventing df statistics for bigrams.

## Risks / Trade-offs

- [Index size grows: bigram postings plus a per-field duplicate] → Bigrams are the price of adjacency without query-time verification; per-field postings duplicate doc-level rows. Mitigated by keeping both writes in the existing single-batch index path and benchmarking indexing cost.
- [All-term statistics partition is hot for prefix scans] → Reads are bounded (`LIMIT cap + 1`) and rare relative to term fetches; a sharded lexicon table is future work if benchmarks demand it.
- [Analyzer changes silently change matches on old indexes] → Explicitly documented as breaking: upgrade requires drop/recreate/reindex (see Migration Plan). Index-time and query-time divergence is impossible within one version because both call the same pipeline.
- [Field-weighted path fetches more data] → Only engaged when weights deviate from defaults or scoping is used; the default path is byte-for-byte the current fetch plan.

## Migration Plan

1. Ship code with new `Storage.create_post_field_terms_cql/1`, extended `create_tables/2`/`drop_tables/2`, and `MigrationGenerator.@search_tables` including the new table (unqualified names, `IF NOT EXISTS`).
2. Operators with existing search tables: drop the search tables, run the new migration (or `create_tables/2`), and reindex all documents. Old tables are never altered in place. Documented in `guides/USAGE_GUIDE.md` (search section) during implementation.
3. Rollback: reverting the library restores old behavior but requires reindexing again with the old analyzer, since new writes use new analysis even in the legacy tables. The new per-field table can simply be dropped on rollback.
4. Validation: unit suites for analyzer/parser/planner/ranking, integration suite against ScyllaDB 5.4 (phrase, prefix, scoped, weighted scenarios), and Benchee search benchmarks compared against the pre-change baseline.

## Open Questions

None blocking. The prefix expansion cap's exact default value and the phrase-bonus scaling are implementation-time tunables within the spec'd behavior (bounded, explicit error, adjacency outranks scattered).
