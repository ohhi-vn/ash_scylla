## Context

The search engine (`AshScylla.Search`) stores postings in two keyspace-global tables (`search_post_terms`, `search_post_fields`) with fixed schemas created today only via the manual `Search.create_tables/2`. The migration pipeline (`AshScylla.Extension` → `AshScylla.MigrationGenerator`) diffs resources against JSON snapshots and emits per-resource `.exs` migrations; `Extension.migrate/1` executes every migration file it finds. The fetch path (`AshScylla.Search.Query.Planner`) uses `repo.query_all/3` with unprepared CQL and one multi-partition `term = ? AND shard IN (0..N-1)` query per analyzed term; `Connection.query_all/4` drains pages serially. `AshScylla.PreparedStatementCache` (ETS-backed, keyed by `{repo, cql, keyspace, opts}`) already exists but is unused by search.

## Goals / Non-Goals

**Goals:**
- One opt-in flag drives both schema lifecycle and latency features, with no changes to `Search` public signatures or query semantics.
- Search-table DDL flows through the existing codegen → migrate pipeline with zero new runtime machinery.
- Correctness parity: every fetch-strategy change must return results identical to the current implementation.

**Non-Goals:**
- Resource-level search DSL / auto-indexing hooks (future work; the `search_enabled` flag and stats table leave room for it).
- Approximate top-K over hot single-term queries (trades correctness; the exact-ranking ceiling stays).
- Index-time concurrency/throughput optimizations beyond what stats maintenance requires.
- Stats backfill tooling — indexing keeps a full-fetch fallback, so missing stats are survivable.

## Decisions

### D1: Opt-in via repo config `search_enabled: true`
- Repo config already carries keyspace/nodes/paths; a keyword there is consistent, and resources/dsl don't need to know about search. Verified against the codegen path: `MigrationGenerator` resolves the repo before generating, so the flag is readable at generation time.
- Alternative considered: always-on emission — rejected (pollutes every keyspace with unused tables). Alternative: resource DSL — premature; no indexing hook exists yet.

### D2: Search migration emitted as a dedicated migration, deduped by snapshot marker
- When `search_enabled: true` and the snapshot directory contains no `search.json` marker, the generator appends a search migration (rendered through the existing `Schema` module with `change/0` returning CQL strings) and writes the marker. No per-resource diff logic is reused — the search schema is fixed, so no attribute/idx diffing applies.
- Alternative: regenerate with `IF NOT EXISTS` every codegen run — rejected (grows migration file count forever, degrades `migrate` runs that replay all files).
- The marker is a JSON file keyed by nothing resource-specific; deleting it regenerates the migration (e.g. when a new stats table column is added in a future version).

### D3: Stats table `search_doc_stats` lives in the same search migration
- Tables: per-term doc frequency (partition `term`, value `df`), a singleton row for `total_docs` (counter), and per-doc length (`post_id`, `length`). Layout to be finalized during implementation within these constraints.
- Maintained by the indexer in the same write path (batch/counters), so queries get selectivity info without extra per-query cost. Caller-supplied `doc_freqs`/`total_docs`/`doc_lengths` options continue to override stored values (ranking semantics untouched).

### D4: Prepared statements via the existing `PreparedStatementCache`
- The fetch CQL is constant per `(keyspace, num_shards)`; prepare once, execute with bound params, including `paging_state` continuation. The candidate-restricted variant (`AND post_id IN (...)`) is NOT prepared — the IN-list size varies per query, so it executes as a simple query with typed params (per-query prepare would negate the benefit).
- Fallback to simple queries when `repo.prepare/2` is unavailable keeps generic repos working.

### D5: Fan-out fetch strategy behind a search option
- New option `fetch_strategy: :multi_partition | :fan_out` (default `:multi_partition`). Fan-out issues one `term = ? AND shard = k` point query per shard concurrently and drains each shard's pages in parallel; the union equals the multi-partition result by construction (same partitions, same rows).
- Per-shard point queries are Scylla's ideal access path; serial cross-page draining is the hot-term latency cliff. Fan-out converts that into parallel page streams.
- Single-round-trip `term IN (...)` batching was considered and rejected: multi-partition scans are slower per round trip, paged IN semantics are awkward, and the win is smaller than fan-out + candidate intersection.

### D6: Rarest-first candidate intersection in the planner
- AND groups order positive terms by stored doc frequency (ascending); the rarest term is fetched fully, then remaining terms fetch with `AND post_id IN (candidates)`, intersecting incrementally. This turns the dominant cost (full hot posting lists) into proportional-to-candidates fetches.
- Terms without stats (missing/stale) fall back to full fetch — results stay identical, only cost changes. OR branches and NOT leaves keep current behavior (full fetch; NOT needs no tf values).
- Phrases already compile to unordered AND of words and inherit this optimization for free.

## Risks / Trade-offs

- [Stats drift on crash between posting writes and counter updates] → Unlogged batches already mean eventual consistency; drift only degrades selectivity ordering and derived ranking accuracy, never correctness. Candidate intersection remains safe because fallbacks fetch full lists.
- [Counter overflow / counter-cell performance in Scylla for doc_freqs on hot terms] → Counters are the standard CQL tool here; monitor. Alternative (durable increments via postings scan) is prohibitively slow.
- [Fan-out opens num_shards concurrent queries per term] → Bounded by existing `@max_fetch_concurrency` machinery; fan-out is opt-in per query.
- [Two fetch strategies = two code paths to keep equivalent] → Strategy equivalence is a spec requirement; benchmark suite (`benchmarks/search_bench.exs`) plus equivalence tests cover it.
- [Existing installs with indexed data lack stats] → Full-fetch fallback keeps results correct; doc_freqs fill in as documents are re-indexed/updated. No migration of data required.

## Migration Plan

1. Phase 1 ships flag + codegen emission + stats-table DDL; nothing changes for projects without the flag. Existing manual `create_tables/2` callers are unaffected (IF NOT EXISTS DDL is idempotent).
2. Phase 2 ships planner/indexer changes; default fetch behavior for existing callers is unchanged until stats exist (fallback path), so no activation step is needed — improvements take effect as the index maintains stats.
3. Rollback: remove the flag (codegen stops emitting search DDL; migration files already generated remain and are idempotent-safe to keep running).

## Open Questions

(None — the remaining layout detail, exact stats-table column shape, is an implementation-level choice constrained by D3.)
