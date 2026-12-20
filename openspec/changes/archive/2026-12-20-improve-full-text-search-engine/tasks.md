# Tasks

## 1. Analyzer foundation

- [x] 1.1 Add order-preserving `Analyzer.analyze_with_positions/2` returning the analyzed token sequence, and reimplement `analyze/2` on top of it with unchanged output, verifying existing analyzer tests pass unmodified.
- [x] 1.2 Add diacritic folding to the normalizer (NFKD, strip combining marks, recompose NFC), verifying tests show `café` ≡ `cafe` and composed ≡ decomposed spellings at both index and query analysis.
- [x] 1.3 Update the tokenizer for internal apostrophes and CJK runs (unigrams plus overlapping bigrams; single-character runs emit the character), verifying tests for hyphenated compounds, contractions, retained numbers, CJK substring and single-character queries.
- [x] 1.4 Complete the Porter stemmer (measure conditions and standard step 2/3/4 tables), verifying stemmer tests including reference Porter examples and non-English terms passing through unstemmed.

## 2. Index storage and phrase postings

- [x] 2.1 Add the `search_post_field_terms` table to `Storage` (create/drop CQL, included in `create_tables/2`/`drop_tables/2`), verifying storage tests and that generated DDL matches the runtime DDL.
- [x] 2.2 Extend builder/updater/deleter to write per-field postings and bigram terms (adjacent analyzed pairs per field, unit-separator joined) in the same batches, with diff-based updates remaining exact, verifying indexer/updater/deleter unit tests and an integration round-trip.
- [x] 2.3 Add the new table to `MigrationGenerator.@search_tables` so codegen emits it (unqualified, `IF NOT EXISTS`) and existing tables are never altered, verifying migration generator tests and a dry-run listing.

## 3. Query language

- [x] 3.1 Rewrite the parser as recursive descent with parentheses, precedence NOT > AND > OR, negation of phrases/groups, and preserved dangling-operator tolerance, verifying parser tests including all legacy syntax cases.
- [x] 3.2 Add prefix terms (`term*`) and field-scoped terms/phrases (`field:term`, `field:"..."`) to the AST with explicit errors for unknown fields, verifying parser tests for each new form and error case.

## 4. Planner fetch paths

- [x] 4.1 Implement phrase fetching via bigram-posting intersection through the bounded-concurrency machinery, following all pages, verifying instrumented-repo tests for adjacency/order, multi-page completeness, and the concurrency bound.
- [x] 4.2 Implement prefix expansion via a bounded lexicon range read on `search_doc_stats` (cap default 128, overridable; overflow returns the explicit expansion-limit error), verifying planner tests for union completeness, bound, and over-cap error.
- [x] 4.3 Implement field-scoped fetching from per-field postings, verifying tests that scoped results equal filtering unscoped results to the field, for terms and phrases.

## 5. Relevance

- [x] 5.1 Plumb `:field_weights` from `AshScylla.Search` through planner (per-field tf fetch only when weights deviate from 1.0 or scoping is present) into ranking, verifying ranking/search tests: title-weighted outranks body-only, defaults identical to current scores, zero weight contributes nothing.
- [x] 5.2 Add phrase-adjacency scoring (bigram tf scaled by constituent IDF, field-weighted when weights are supplied), verifying ranking tests that adjacent in-order matches outrank scattered matches at equal term frequencies.

## 6. Integration, benchmarks, and docs

- [x] 6.1 Add integration tests against ScyllaDB 5.4 covering phrase adjacency/order rejection, prefix search, field scoping, field-weighted ordering, and diacritic/CJK round-trips, verifying `mix test.integration.required` passes where a database is provisioned.
- [x] 6.2 Add phrase/prefix/field-weighted scenarios to `benchmarks/search_bench.exs`, run the suite against the baseline, and document any scenario slower beyond benchmark noise before retaining it.
- [x] 6.3 Update `guides/USAGE_GUIDE.md` (search section: phrase semantics, new query syntax, field weights, and the BREAKING drop/recreate/reindex upgrade steps) and the `AshScylla.Search` moduledoc, verifying documented examples match the new tests.
- [x] 6.4 Run the full gates — format check, warning-free compile, strict Credo (both configs), Dialyzer, unit tests with coverage ≥ 85%, and the required integration suite — verifying each exits 0.

## Workflow follow-up

- Archive the change after review requirements are satisfied (this syncs the delta specs into the main specs).
- Verify the archived result with `openspec validate --specs` and `openspec list`.
