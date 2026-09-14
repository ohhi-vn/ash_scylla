## 1. Phase 1 — Repo flag & search-table DDL

- [x] 1.1 Add `search_enabled` repo config key: accessor on `AshScylla.Repo` macro (default `false`) and document it in the repo moduledoc; verify with a unit test reading true/false/absent configs
- [x] 1.2 Add stats-table DDL to `AshScylla.Search.Storage` (`create_doc_stats_cql/1`, drop statements, and include it in `create_tables/2`/`drop_tables/2`); verify `create_tables` emits three statements and unit tests pass
- [x] 1.3 Implement search migration emission in `AshScylla.MigrationGenerator`: when `search_enabled?/0` is true and no `search.json` snapshot marker exists, append a `Schema`-based migration with the three `CREATE TABLE IF NOT EXISTS` statements (unqualified table names) and write the marker; verify `--dry-run` prints the search migration and repeat runs produce no duplicate file
- [x] 1.4 Verify `mix ash.migrate --dry-run` reports the search migration among files to execute, and real execution succeeds idempotently against existing tables (integration test or manual run against podman Scylla)

## 2. Phase 2a — Index-time statistics

- [x] 2.1 Extend `Indexer.Builder`/`Indexer` to maintain stats on index: bump `total_docs` counter, increment per-term doc frequencies, write document length; verify indexing a doc produces consistent stats values
- [x] 2.2 Extend updater and deleter to keep stats consistent on update/delete (diff-based df deltas, decrement on delete); verify update/delete scenarios from the spec via tests
- [x] 2.3 Add stats read helpers on `Storage` (fetch doc_freqs for a term list, total_docs, doc lengths); verify read helpers against seeded data

## 3. Phase 2b — Fetch execution

- [x] 3.1 Route posting fetches through prepared statements via `PreparedStatementCache` (constant per keyspace/num_shards), keeping simple-query fallback; verify a fetch test exercises the prepared path and fallback path
- [x] 3.2 Add `fetch_strategy: :multi_partition | :fan_out` search option: fan-out issues one per-shard point query per shard concurrently with parallel page draining; verify fan-out and multi-partition return identical results on the same index (equivalence tests)
- [x] 3.3 Implement rarest-first candidate intersection in the planner: order AND-group positive terms by stored doc freq, fetch rarest fully, fetch remaining terms with `AND post_id IN (candidates)` intersecting incrementally, with full-fetch fallback when stats are missing; verify equivalence tests pass and mixed rare/hot test fetches candidates
- [x] 3.4 Wire stored stats into ranking as derived defaults only — caller-supplied `doc_freqs`/`total_docs`/`doc_lengths` options still override; verify override precedence with tests

## 4. Verification & docs

- [x] 4.1 Run the full test suite (`mix test`) and confirm no regressions in existing search tests
- [x] 4.2 Run `benchmarks/search_bench.exs` before/after comparison and record latency results for fan-out and candidate intersection; confirm improvement on the mixed rare/hot query shape
- [x] 4.3 Update `Search` moduledoc and README quick-start section: `search_enabled: true` flag, migration lifecycle, and the new `fetch_strategy` option
