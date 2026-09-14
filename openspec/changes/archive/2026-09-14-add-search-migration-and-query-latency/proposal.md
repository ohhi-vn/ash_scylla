## Why

The search engine's inverted-index tables (`search_post_terms`, `search_post_fields`) can currently only be created by manually calling `AshScylla.Search.create_tables/2` — they are invisible to `mix ash.codegen` and `mix ash.migrate`, so bootstrapping a keyspace with search requires a hand-written step. At the same time, the query path has measurable latency inefficiencies: every posting fetch is an unprepared simple query (server re-parses CQL each time), and hot-term posting lists drain page-by-page serially, fetching rows the boolean intersection will mostly discard.

## What Changes

- Add opt-in repo configuration `search_enabled: true` (repo config keyword, default `false`).
- When enabled, `mix ash.codegen` generates a dedicated search-tables migration (via the existing `AshScylla.Extension` / `MigrationGenerator` pipeline) containing idempotent `CREATE TABLE IF NOT EXISTS` DDL for the search tables, emitted once and deduplicated by a snapshot marker.
- `mix ash.migrate` needs no new machinery — it already executes any generated migration file — but must run the search migration's statements correctly alongside resource migrations.
- Extend the search-tables DDL set with a document-statistics table (doc frequencies per term, total docs, document lengths) maintained at index time, which is required by the latency work and ships in the same migration.
- **Phase 2 (query latency):** posting fetches use prepared statements (reusing `AshScylla.PreparedStatementCache`); an optional shard fan-out strategy fetches per-shard point queries concurrently instead of one multi-partition `shard IN (...)` query; document frequencies enable rarest-first candidate intersection, where subsequent terms are fetched with `AND post_id IN (candidates)` so hot terms never flood the client with rows that will be discarded.
- No changes to query syntax, ranking semantics, or the public `AshScylla.Search` function signatures.

## Capabilities

### New Capabilities

- `search-migrations`: Lifecycle of the search engine's schema through `mix ash.codegen` and `mix ash.migrate` — opt-in flag, generated DDL, dedup behavior, and statement execution.
- `search-query-latency`: Execution contract of posting-list fetches — prepared statements, fetch strategies (multi-partition and shard fan-out), and rarest-first candidate intersection driven by stored document statistics.

### Modified Capabilities

(none — the project has no existing specs)

## Impact

- **Code:** `lib/ash_scylla/extension.ex`, `lib/ash_scylla/migration_generator.ex` (codegen emission), `lib/ash_scylla/search/storage.ex` (stats table DDL), `lib/ash_scylla/search/query/planner.ex` and `lib/ash_scylla/connection.ex` (fetch execution), `lib/ash_scylla/search/indexer/*` (stats maintenance), `lib/ash_scylla/repo.ex` (config key).
- **API:** New repo config key `search_enabled: true`; `Search.create_tables/2` remains available for manual setup (now redundant but harmless).
- **Compatibility:** Existing keyspaces that created search tables manually are unaffected — generated DDL is `IF NOT EXISTS`-idempotent. Databases with indexed content need a stats backfill before rarest-first intersection can rank term selectivity (falls back to current full-fetch behavior when stats are missing).
- **Benchmarks:** `benchmarks/search_bench.exs` is the before/after proof surface.
