# Design

## Context

See `proposal.md` for motivation. This design covers how the four capabilities in `specs/` are realised.

The shape of the existing code constrains the approach significantly:

- `AshScylla.DataLayer` (`lib/ash_scylla/data_layer.ex`, ~2700 lines) is a single flat module implementing `Ash.DataLayer` plus `Ash.Extension`. Every callback lives here.
- `AshScylla.Query` (`lib/ash_scylla/query.ex`) is the single query struct passed through the pipeline. It **already declares** `:distinct`, `:keyset`, `:group_by`, `:aggregates`, `:upsert_fields`, `:upsert_identity` fields — they are simply never populated. The struct was designed for the features that are missing; the wiring is absent.
- `AshScylla.DataLayer.QueryBuilder` (`query_builder.ex`) already contains a `DISTINCT` select branch, a `build_keyset_clause/1`, a `build_group_by/1`, and an `build_aggregate_clause/1` — all unreachable from the data layer.
- `AshScylla.Connection.query_all/4` (`connection.ex:337`) already drains Xandra `paging_state` pages and returns every row. It is used only by the search subsystem; the data layer calls `repo.query/3`, which returns a single `%Xandra.Page{}`.
- `AshScylla.DataLayer.Pagination` implements Xandra `paging_state` cursors and is called by nothing in the data layer.
- `AshScylla.DataLayer.QueryOptimizer` computes page sizes, speculative retry, token routing and profiling, and is called by nothing in the data layer.
- `AshScylla.DataLayer.FilterValidator` has eight validators; only `validate_filters/2` is wired into the runtime path.
- The `scylla` DSL (`data_layer/dsl.ex`) is a hand-rolled macro, not a Spark DSL section, and stores everything in a module attribute map read through `__ash_scylla__/1`. 14 of its 25 options are never read outside `dsl.ex`.
- `AshScylla.DataLayer.SecondaryIndex` already carries a `:options` keyword that the migration generator never renders.

Two independent Ash→CQL type maps exist (`data_layer.ex:2532-2597` and `data_layer/types.ex:43-69`), and `AshScylla.DataLayer.ash_type_to_cql/1` is the one the query builder actually uses.

Constraints that are not negotiable:

- **CQL has no `OFFSET`, no `OR` across different columns, and `SELECT DISTINCT` only applies to partition-key columns.** These are database facts, not library limitations, and the design must reject rather than fake them.
- **Ash 3.33 is the pinned version** (`mix.exs:144`). The data layer must implement the callback signatures *this* version invokes, not a newer one.
- **CQL `ALLOW FILTERING` is an anti-pattern** the library already tries to avoid (`FilterValidator`). Any new query path must not casually introduce it.
- **No new runtime dependencies.** The CI work uses the `scylladb/scylla:5.4` image the container harness already pulls.

## Goals / Non-Goals

**Goals:**

- Make `AshScylla.DataLayer.can?/2` a truthful contract: whatever it reports as supported is implemented and correct, and whatever it reports as unsupported is refused by Ash before a statement is built.
- Populate the already-declared-but-dead fields on `AshScylla.Query` (`:distinct`, `:keyset`, `:group_by`, `:aggregates`, `:upsert_identity`) so the existing QueryBuilder branches become reachable instead of being rewritten.
- Reuse the existing dead code (`Connection.query_all/4`, `Pagination`, `QueryOptimizer`, the unused `FilterValidator` validators, `SecondaryIndex.options`) rather than adding parallel implementations.
- Make the `scylla` DSL a truthful declaration surface: every accepted option affects behaviour, and options the data layer cannot honour are rejected at compile time.
- Make the test suite an actual gate: CI runs the database-backed suite, and a test that cannot reach its database is visibly skipped rather than silently green.
- Keep the change additive at the public API surface wherever possible; where a behaviour must change (silent `=` fallback, silently truncated reads), change it loudly and document it.

**Non-Goals:**

- Supporting CQL features that do not exist: `OFFSET`, cross-column `OR` in a single statement, `DISTINCT` on non-partition-key columns, joins, lateral joins, `UNION`/`INTERSECT`.
- Full `AshGraphql` / `AshJsonApi` / `Ash.Policy` integration or test harnesses. The library does not depend on them; this change makes the data layer behave correctly *under* them, without adding those dependencies.
- `has_many :through` relationships, union/polymorphic types, and streaming reads that yield rows lazily. The last is explicitly reported as unsupported rather than silently truncated.
- Rewriting the `scylla` DSL as a Spark DSL section. That is a large, orthogonal refactor; this change keeps the current macro shape and only makes it truthful.
- Changing the `AshScylla.Search` subsystem, which already ships its own specs (`search-migrations`, `search-query-latency`).
- Performance work on the search path.

## Decisions

### D1 — The contract is fixed by the data layer, not by Ash

`can?/2` currently returns `true` for features the implementation does not deliver, and Ash acts on that answer: it builds filter expressions the query builder cannot translate, it calls `add_calculation/4` which does not exist, it delegates keyset pagination to the data layer which does not implement it.

**Decision:** the implementation is changed to satisfy the contract where the database allows it, and `can?/2` is narrowed where it does not. Ash is not patched or worked around.

**Concretely:**

| Capability | Current | Decision |
|---|---|---|
| `:expression_calculation` | `true`, `add_calculation/4` missing | Keep `true`; implement `add_calculation/4`, `add_calculations/3`, and `calculate/3` with Ash 3.33's real signatures. |
| `:keyset` | `true`, never implemented | Keep `true`; implement the keyset path (D4). |
| `:offset` | `false`, `offset/3` missing | Keep `false`; implement `offset/3` to raise on a non-nil offset so no path can silently drop it. |
| `{:filter_expr, expr}` | blanket `true` | Narrow to a per-operator check (D3). |
| `{:aggregate_relationship, rel}` | blanket `true` | Narrow to the relationship types the grouped-aggregate path (D5) actually serves. |
| `{:aggregate, kind}` / `{:query_aggregate, kind}` | `true` for 5 kinds | Keep, but make the field resolution strict (D5). |
| `:distinct` | `true`, never emitted | Keep; implement (D2). |

**Alternative considered:** keep `can?/2` as-is and raise at runtime. Rejected — Ash's contract is that `can?/2` gates what is offered, and a `true` that leads to a crash is the failure mode this change exists to remove.

**Alternative considered:** implement `add_calculation/4` by ignoring the calculation and returning the query unchanged. Rejected — it would satisfy the callback while silently dropping data.

### D2 — Distinct is implemented in the `Query` struct, and the CQL restriction is surfaced

`distinct/3` currently writes the distinct columns into `Query.select`, so the generated statement is `SELECT id FROM t` — no `DISTINCT` — and the `QueryBuilder`'s `DISTINCT` branch is unreachable.

**Decision:** `distinct/3` populates `Query.distinct` (the field already exists for this). `QueryBuilder.build_select_clause/4` already emits `SELECT DISTINCT` when `Query.distinct` is set, so the change is to stop overloading `Query.select` and to reach the existing branch.

Because CQL permits `SELECT DISTINCT` only over partition-key columns, the data layer validates the requested columns against the resource's partition key. Columns that cannot be selected distinctly produce an explicit `AshScylla.Error` naming them, rather than a statement the server will reject with an opaque message.

**Alternative considered:** emulate distinct for arbitrary columns with a `GROUP BY` query. Rejected — CQL's `GROUP BY` requires every non-aggregated selected column to appear in the group, so it cannot express "distinct over this one column" without changing the selected shape. Rejecting is honest; faking it is not.

### D3 — Filter-operator fidelity is enforced twice: at `can?/2` and at translation

`raw_comparison_cql/7` ends with `Map.get(@operator_mapping, op, "=")`. Any operator absent from the map becomes an equality test. Combined with `can?({:filter_expr, _})` returning `true` for everything, an operator such as `is_distinct_from` — which Ash's changeset code explicitly checks for — silently becomes `=`.

**Decision:** two layers.

1. `can?({:filter_expr, expr})` inspects the `Ash.Query.Operator` / `Ash.Query.Function` struct it is given and returns `true` only for the operators the query builder can translate. Ash then refuses to build the filter at all, and the user gets Ash's own "filter not supported" error at the right layer.
2. The translation fallback becomes an explicit error. An operator with no CQL equivalent raises `AshScylla.Error` naming the operator; it never becomes `=`.

**Alternative considered:** enumerate operator struct modules in a hardcoded allow-list in `can?/2`. Rejected as brittle — it duplicates the `@operator_mapping` table and will drift. The allow-list is instead **derived** from the same table the translator uses, so the two can never disagree.

**Note on `OR`:** cross-column `OR` is already handled correctly — the query builder raises with an `or_split` payload and `run_query/2` splits the query into two statements merged by primary key. That behaviour is preserved and covered by tests, not changed.

### D4 — Keyset pagination is driven from `context.data_layer.keyset_opts`

`can?(:keyset)` is `true` and `data_layer_keyset_by_default?/0` returns `true`, so Ash *delegates* keyset pagination to the data layer: it sets `context.data_layer.keyset_opts` (containing `:after` / `:before` cursors and `:limit`) and expects the data layer to constrain the query. `AshScylla.Query.keyset` is never assigned, so the cursor is silently ignored and every page returns the same rows.

**Decision:** `transform_query/1` — which already runs on every read and already reads `context` — extracts `keyset_opts` from the query context, decodes the cursor, and populates `Query.keyset` with the cursor's sort values and direction. `QueryBuilder.build_keyset_clause/1` already knows how to render a keyset clause from `%{partition_keys: [...], values: [...], direction: :after | :before}`; the change is to feed it real data.

The cursor is Ash's standard `term_to_binary` + Base64 encoding of the sort values. Decoding reuses `Ash.Page.Keyset.filter/4`, which already handles decoding, zipping against the sort, casting to the resource's types, and raising `Ash.Error.Page.InvalidKeyset` for a malformed cursor. The data layer does not define its own cursor format — that would break `Ash.Page.Keyset` cursors issued to clients.

**Alternative considered:** implement the cursor format independently in `AshScylla.DataLayer.Pagination` (which already has `encode_cursor/1` / `decode_cursor/1` over Xandra `paging_state`). Rejected — Ash's keyset cursor is a *sort-value* cursor, not a server `paging_state` cursor. They are different mechanisms with different failure modes (the server cursor is invalid across topology changes; the sort cursor is not). The existing `Pagination` module stays as the `paging_state` helper for the search path, and the two are not conflated.

**Consequence:** `Ash.Page.Keyset` requires the record's sort values. The data layer must therefore know the query's sort. `Query.sorts` already carries it.

### D5 — Aggregates move from N+1 to a single grouped statement

`add_aggregate/3` stores the aggregate in `Query.context[:aggregates]`, never in `Query.aggregates`, so `QueryBuilder.build_aggregate_clause/1` is unreachable. The data layer then computes each record's aggregate with a separate query per record (`attach_aggregates/5`), parallelised with `Task.async_stream`. For a 1000-row read that is 1000 statements.

**Decision:** two aggregate paths, chosen by shape.

- **Aggregate over the resource itself** (`Ash.count(query)`, `Ash.sum(query, :field)`) keeps the existing dedicated `run_aggregate_query/3` path, with two corrections: `SUM`/`AVG`/`MIN`/`MAX` resolve to a concrete field (today `resolve_aggregate_field(nil, _)` returns `"*"`, which can emit the invalid `SUM(*)`), and `GROUP BY` is honoured by populating `Query.group_by` (the field and the `QueryBuilder.build_group_by/1` branch both already exist).
- **Aggregate attached to a read** is computed with **one grouped statement over the related table** — `SELECT <fk>, COUNT(*) FROM <related> WHERE <fk> IN (<primary keys of the read>) GROUP BY <fk>` — and the results are merged into the records in memory. This serves `belongs_to`, `has_many` and `has_one` relationships alike, because in each case the foreign key lives on the related table.

The second path requires the relationship's target resource to have a queryable foreign key column, which is already the library's rule for any relationship load. Where it does not hold, the request fails with an explicit error.

**Alternative considered:** keep per-record aggregates and simply parallelise further. Rejected — the statement count still grows linearly with the page size, which is the actual defect the spec targets.

**Alternative considered:** implement the grouped statement generically for arbitrary aggregate filters. Rejected for this change — arbitrary aggregate filters are `can?(:aggregate_filter) == false` today, and widening that is a separate capability.

### D6 — Changeset filters become part of the write's `WHERE` clause

`can?(:changeset_filter)` is `true`, so Ash builds `changeset.filter` — the mechanism behind `optimistic_lock` and filter-based policies. The data layer ignores it: `do_update_non_empty/5` builds its `WHERE` from the primary key only, and `do_delete/3` uses the filter *solely* to decide whether to append `ALLOW FILTERING`.

**Decision:** both `do_update_non_empty/5` and `do_delete/3` render the changeset filter into the `WHERE` clause, combined with the primary-key clause with `AND`. The filter is an Ash expression list; it is converted with the existing `QueryBuilder` filter translation, so it gets the same operator fidelity rules as a read filter (D3).

`ALLOW FILTERING` is appended only when the filter references a column that is neither a primary-key column nor covered by a secondary index — the same rule `FilterValidator` already applies, which is why the unused `validate_base_filter/1` and `validate_relationship_filters/2` validators are wired in here (D8).

**Consequence:** optimistic locking starts actually working. A write whose filter no longer matches fails with a stale-record error and leaves the row untouched. This is a behaviour change for applications that were relying on the filter being ignored; it is the point of the change.

### D7 — Reads drain every page, and the existing `query_all` is the mechanism

`run_query/2` calls `repo.query/3`, which returns a single `%Xandra.Page{}`. A read matching more rows than fit in one page is silently truncated. `AshScylla.Connection.query_all/4` already drains `paging_state` until exhausted.

**Decision:** the data layer's read path uses the page-draining path, and applies the query's `LIMIT` to the accumulated rows rather than relying on the server-side limit alone (Xandra's `LIMIT` applies per page, not per query).

**Alternative considered:** use Xandra's `paging_state` cursor and let the client page explicitly. Rejected — Ash's pagination contract is "one call returns the whole result set for the query", and Ash's own keyset/offset pagination layers on top of that. Draining internally is the correct shape.

**Consequence:** reads that previously returned a truncated result now return the full result. Applications that relied on truncation will see more rows — this is a correctness fix, and the CHANGELOG must call it out as a behavioural change.

### D8 — Dead helper modules are wired in rather than reimplemented

Several modules were written and never connected. The change connects them instead of writing new equivalents, and deletes or folds away the ones that cannot be justified.

| Module | Disposition |
|---|---|
| `Connection.query_all/4` | Used by the read path (D7). |
| `DataLayer.Pagination` | Kept as the `paging_state` cursor helper for the search path; **not** wired into the Ash read path (D4 explains why the two cursor kinds differ). |
| `DataLayer.QueryOptimizer` | Its `optimal_page_size/1` and `speculative_retry` results are fed into the read path's execution options; `analyze/1`, `estimate_cost/1`, `token_aware_hint/1`, `profile_query/1` remain advisory helpers and are documented as such. |
| `FilterValidator.validate_base_filter/1`, `validate_relationship_filters/2`, `validate_or_filters/1`, `validate_aggregate_filters/2`, `validate_calculation_filters/2`, `validate_exists_filters/2` | Wired into the paths they describe, or deleted if the path they describe is not supported. |
| `DataLayer.ash_type_to_cql/1` (in `data_layer.ex`) | Consolidated into `DataLayer.Types` as the single type map; the duplicate in `data_layer.ex` is deleted. |
| `QueryBuilder.build_aggregate_clause/1`, `build_group_by/1`, `build_keyset_clause/1`, `build_select_clause/4`'s `DISTINCT` branch | Reachable once D2, D4 and D5 populate the corresponding `Query` fields. |

**Alternative considered:** leave the dead modules and add parallel implementations in the data layer. Rejected — it deepens the duplication the audit already found.

### D9 — Tenant reaches the CQL; the tenant is a first-class query input

`can?(:multitenancy)` is `true` and `set_tenant/3` stores the tenant on `Query.tenant`, but `build_query_opts(resource, _tenant)` discards it. The `:context` strategy therefore isolates nothing. The moduledoc's claim of "keyspace-based multitenancy" is not implemented.

**Decision:** two levels of tenant support, both making the tenant reach the server.

- **Attribute strategy** (the default): the tenant is added as a filter on the resource's multitenancy attribute, using the same `QueryBuilder` translation as any other filter. This is what `set_tenant/3` already does for the `:attribute` strategy — the gap is that the filter is added to the query but the tenant value is not reliably carried, and that the `:context` strategy is a no-op.
- **Keyspace strategy**: a resource may declare that tenants are separated by keyspace. The tenant then selects the keyspace, and the resource's statements are issued against that keyspace instead of the resource's or repository's.

**Decision on `:context` strategy:** it is defined as "the tenant is not a row-level attribute; the application isolates it some other way". Rather than inventing semantics, `can?(:multitenancy)` is narrowed to the strategies the data layer implements, and the `:context` strategy's tenant is surfaced in the execution context so that a keyspace-per-tenant deployment can select on it.

**Alternative considered:** keyspace-per-tenant for every tenant strategy. Rejected — one keyspace per tenant value is impractical at scale and changes the connection/keyspace model fundamentally. It is offered only as an explicit opt-in declaration.

### D10 — Domain is a first-class input to resource resolution

`resource_to_query/2` accepts a domain and ignores it (`_domain`). The domain currently influences only the derived table name (`last two module segments`). `Ash.Domain` in Ash 3.33 has no `data_layer` config key, so there is no domain-level data-layer binding to add — the data layer is bound per resource, and that stays.

**Decision:**

- `resource_to_query/2` uses its `domain` argument. The domain contributes to the table name derivation, to repository resolution (a resource that declares no repository uses the repository configured for its domain, if any), and to keyspace resolution.
- **Repository resolution order** becomes: resource's `scylla { repo }` declaration → the repository configured for the resource's domain → the resource's `@repo` module attribute → error naming the resource. The domain is consulted before the module attribute, because a domain-level repository is the more specific intent in a multi-domain app.
- **Keyspace resolution order** stays: resource's `scylla { keyspace }` → repository's configured keyspace. The domain does not introduce a third level, because Ash domains have no keyspace concept; a domain's keyspace is expressed by the repository that serves it.
- **Table-name derivation** keeps the existing "last two module segments" rule, which is what already prevents two same-named resources in different domains from colliding. It is formalised as a documented rule with a test, and an explicit `scylla { table }` declaration always wins.

**Decision on migration snapshots:** the generator already keys snapshots by the full resource module path, so two same-named resources in different domains get separate snapshots. The change formalises this and adds the cross-domain execution path (D11).

### D11 — Cross-domain migration generation and execution

`mix ash_scylla.generate_migrations` already accepts `--domains` and already discovers domains across an umbrella. Execution, however, resolves one keyspace per run.

**Decision:** the migrator resolves a target keyspace **per resource**, not per run. A migration generated for a resource in domain A is applied to domain A's keyspace, and one for domain B to domain B's, in the same run. The run's report identifies the domain each migration belongs to.

This requires the generated migration to record the keyspace it targets (or the domain/resource it belongs to) rather than relying on the session's `USE` keyspace. The existing "unqualified table names" convention from the `search-migrations` spec is preserved by having the migrator qualify the table at execution time from the recorded target — the migration file itself stays environment-independent.

**Alternative considered:** keep one keyspace per migration run and require one run per domain. Rejected — it makes the common multi-domain deployment (one app, one keyspace per domain) a manual multi-command ritual, and it is exactly the "complex app with multi domains" case this change targets.

### D12 — The `scylla` DSL becomes a truthful declaration surface, kept as a macro

The DSL stores options in a module attribute map and exposes them via `__ash_scylla__/1`. 14 of 25 options are never read. The DSL is also not a Spark DSL section, so `mix ash.codegen` does not see it.

**Decision:** keep the macro shape (converting to a Spark section is a large orthogonal refactor) and make the options truthful.

- **Every accepted option is either honoured or rejected at compile time.** The macro's AST pre-walk already validates the option name; it is extended to validate values and incompatible combinations.
- **Inert options are implemented or removed.** `identity`, `pagination`, `per_action_consistency`, `multitenancy`, `aggregate`, `calculation`, `description`, `preparation`, `change`, `validation`, `pipeline`, `relationship`, `code_interface` are each either wired to a real effect or deleted from the accepted set with a compile-time error naming them.
- **New options:** `partition_key` / `clustering_key` (with `clustering_order`) to express the physical key layout; today a composite primary key always becomes a composite *partition* key, and the migration generator has no way to express `PRIMARY KEY ((a), b)`.
- **`SecondaryIndex.options` is rendered** into the generated `CREATE INDEX` statement, so the options the struct already carries reach the DDL.

**Alternative considered:** implement the DSL as a Spark DSL section so `mix ash.codegen` can see it. Rejected for this change — it changes the DSL's public shape (options would become `Spark.Options` schemas) and is a breaking change for every existing resource, for no gain in the capabilities this change targets.

### D13 — CI provisions ScyllaDB; the suite reports skips explicitly

The audit found three distinct defects in the test setup:

1. **CI never starts a database.** `.github/workflows/ci.yml` runs `mix test --exclude integration`, so the 232 integration tests are never executed anywhere.
2. **160 "log a warning and pass" sites** across 14 integration files. A DB-backed test that cannot reach a database logs `No ScyllaDB connection available — skipping test` and returns `assert true`. The suite reports green.
3. **74 hermetic tests are mis-tagged `:integration`** (`unit/types/type_conversion_test.exs`, `unit/types/atom_type_roundtrip_test.exs`, `unit/connection/connection_test.exs`, `integration/bulk_create_chunking_integration_test.exs`, `integration/filter_rejection_integration_test.exs`) and are therefore excluded from the default `mix test` — they use fake repos or unreachable-node probes and need no database.
4. `test/integration/basic_integration_test.exs` is a single `@tag :skip` assertion of `true`.
5. The multi-domain integration file's database-backed tests are no-ops in the default container path: the setup stops the connection and returns `%{conn: nil}`.

**Decision:**

- **CI:** add a `services:` block running `scylladb/scylla:5.4` on port 9042 with a healthcheck, and a job step that runs the database-backed suite against it (`SCYLLA_DIRECT=1`, `SCYLLA_HOST=127.0.0.1`). The existing `test.integration.direct` alias already sets `SCYLLA_DIRECT`, so the harness is reused rather than rebuilt.
- **Skips:** replace the log-and-pass pattern with ExUnit's own skip mechanism, so an unreachable database produces a counted, visible skip. A shared test helper exposes `skip_without_database!/1`. A run configured to *require* a database fails when none is reachable, rather than reporting success.
- **Tagging:** the five mis-tagged files are retagged so the default `mix test` covers them. The tag is corrected at the file level, and a unit test asserts the tagging convention so it cannot regress.
- **Placeholder:** `basic_integration_test.exs` is deleted.
- **Multi-domain:** the multi-domain integration file's setup is restructured so the container path keeps a live connection and the database-backed tests actually execute.

**Decision on CI runtime:** the database-backed job runs in addition to the existing unit job, not in place of it. The unit job stays fast and DB-free; the database-backed job is the one that provisions the service.

### D14 — Edge-case coverage is added as its own matrix

The spec enumerates the edge cases; the design adds how they are organised.

**Decision:** a new `test/integration/edge_cases/` group, one file per concern, so a failure names its area:

- `empty_and_null_test.exs` — empty result sets, null attributes, empty collections, null elements inside collections.
- `text_encoding_test.exs` — non-ASCII, embedded single quotes, values resembling CQL syntax.
- `pagination_edges_test.exs` — page beyond the last, cursor on the last row, empty table, page-size boundary.
- `write_failures_test.exs` — duplicate primary key, missing required attribute, server-side error mapping.
- `concurrency_and_timeouts_test.exs` — concurrent writers, statement timeout, connection lost mid-run.
- `ttl_test.exs` — expiry, update of a row that already has a TTL.
- `multi_domain_integration_test.exs` (extended) — two domains, two repositories, a migration run spanning two domains, tenant isolation.

**Decision on the 128 KB / 256 KB batch byte limits:** `chunk_batch/2` chunks by statement count only, and the documented byte limits are never measured. The change makes the byte limits real (measured against the encoded statement) and tests them, because a batch that exceeds the server's size limit fails at execution rather than at chunking time.

**Alternative considered:** fold the edge cases into the existing integration files. Rejected — the existing files are already large (the largest is 35 KB) and are organised by feature rather than by edge-case class, so a failure would not localise.

## Risks / Trade-offs

**[Ash's `can?/2` narrowing breaks applications that relied on silently-degraded behaviour]** → Applications using `is_distinct_from` filters, cross-column `OR`, or `has_many` relationship aggregates will now get an explicit error where they previously got wrong results. This is intentional, but it is a breaking change for those applications. Mitigation: the CHANGELOG documents each narrowing with the exact error and the supported alternative, and the change ships a minor version bump, not a patch.

**[Applying changeset filters changes write semantics for existing applications]** → An application that relied on `optimistic_lock` being ignored will now see stale-record errors, and its update WHERE clause becomes wider. Mitigation: the change is announced in the CHANGELOG as a behavioural fix; the risk is limited to resources that declare an `optimistic_lock` change, which was never working.

**[Draining all pages changes read cost]** → A read that previously returned one page now issues N page requests and returns N× the rows. For a large result set this is a latency and memory change. Mitigation: the read path keeps the server-side `LIMIT` per page and applies the query limit to the accumulated result; keyset pagination (D4) is the recommended way to page large sets, and the keyset path is now actually functional.

**[The grouped-aggregate rewrite (D5) changes the statement shape for every read that carries an aggregate]** → A regression here breaks aggregate reads broadly. Mitigation: the aggregate path keeps its current per-record implementation behind a flag during development and the switch is flipped by a single well-tested function; the grouped path is covered by dedicated tests that assert the same results as the per-record path on the same fixture data.

**[The `can?({:filter_expr, expr})` allow-list derived from the operator table can drift from the translator]** → A new operator added to the table becomes claimable by `can?/2` before the translator handles it. Mitigation: both read the *same* table, so the table is the single source of truth; the risk is confined to the table itself, which is unit-tested per operator.

**[Per-resource keyspace resolution in the migrator (D11) changes the shape of the generated migration files]** → Existing generated migration files assume the session keyspace. Mitigation: the migrator supports both shapes — a migration with a recorded target uses it, a migration without one falls back to the session keyspace — so existing generated files keep working.

**[Making the suite honest will surface previously hidden failures]** → Enabling CI's database-backed job and removing the log-and-pass pattern will likely turn some currently-green tests red on the first run. Mitigation: the work is sequenced so the suite's own hygiene fixes (tagging, placeholders, skip mechanism) land before the behavioural fixes, so red tests can be attributed; the first CI run is expected to surface real defects, which is the point.

**[The ScyllaDB service in CI is slow and flaky]** → Container startup, image pulls and healthcheck timing are a common source of CI flakiness. Mitigation: the healthcheck gates the job, the image is the same `scylladb/scylla:5.4` already used locally, the job is separate from the unit job so a flake there does not block the fast path, and the suite's skip mechanism means a genuinely unavailable database produces visible skips rather than a hard failure of unrelated work.

**[A 2700-line `data_layer.ex` is the wrong home for the new logic]** → The change adds callbacks and helpers to an already very large module. Mitigation: new logic that is not a callback goes into focused modules (`DataLayer.Calculations`, `DataLayer.Aggregates`, `DataLayer.Keyset`, `DataLayer.Tenant`), and the data layer delegates to them. A wholesale split of `data_layer.ex` is out of scope for this change.

**[`calculate/3` changes signature, breaking any direct caller]** → `calculate/3` currently has the wrong signature and raises `MatchError`; any caller relying on the current shape is relying on a broken function. Mitigation: the new signature matches Ash 3.33 exactly, and the direct-caller surface is covered by tests.

**[Two type maps exist and consolidating them is a behaviour change]** → `DataLayer.ash_type_to_cql/1` and `DataLayer.Types.cql_type_mapping/0` currently agree, but consolidating them could change a mapping for a type where they do not. Mitigation: the consolidation is a pure refactor with a test that asserts the two maps produce identical output for every Ash type before either is deleted.

## Migration Plan

1. **Test-suite hygiene first** (D13, D14): fix the tagging, delete the placeholder file, introduce the shared skip helper, restructure the multi-domain integration setup, and add the CI service job. Landing this first means the rest of the work is measured by a suite that is actually running. Expected: the first CI database-backed run surfaces real failures in the existing suite; those are fixed in this step.
2. **Consolidate the type maps** (D8) and wire the unused `FilterValidator` validators (D8). Both are behaviour-preserving refactors with tests, landed independently so they can be reverted without affecting the behavioural work.
3. **Correctness fixes** (D2, D3, D6, D7): distinct, operator fidelity, changeset filters, page draining. Each is independently testable and independently revertible. D6 (changeset filters) is the one with user-visible behaviour change and gets its own CHANGELOG entry.
4. **Keyset and aggregates** (D4, D5): the two largest pieces. D4 first, since it depends only on the existing `Query.keyset` field and `QueryBuilder.build_keyset_clause/1`. D5 second, behind the flag described in Risks.
5. **Calculations** (D1): implement `add_calculation/4`, `add_calculations/3` and the correct `calculate/3`. This is additive — it makes a previously crashing path work — and carries the lowest risk of the behavioural changes.
6. **Multi-domain and DSL** (D9, D10, D11, D12): tenant propagation, domain-aware resolution, per-resource keyspace in the migrator, and the DSL truthfulness pass. The DSL pass is last because it is the most likely to need iteration with users.
7. **Release:** minor version bump, CHANGELOG entry per behavioural change, and a migration note for the generated-migration shape (D11) explaining that both shapes are supported.

**Rollback:** each step above is a separate commit touching a distinct set of files, so a step can be reverted independently. The three behavioural changes (D6 changeset filters, D7 page draining, D3 operator narrowing) each carry a CHANGELOG entry and can be reverted in isolation. The DSL changes (D12) are confined to `data_layer/dsl.ex` plus the consumers of the options they add, and are revertible as one commit. No stored data is migrated by any step, so no data rollback is needed.

## Open Questions

- Whether the keyspace-per-tenant strategy (D9) should be a distinct DSL option or a variant of the existing `multitenancy` block. Deferred: it does not change the spec's requirements, only the syntax of a declaration, and can be settled when the DSL truthfulness pass (D12) is written.
- Whether `QueryOptimizer`'s advisory helpers (`analyze/1`, `estimate_cost/1`, `token_aware_hint/1`, `profile_query/1`) should be exposed as a public diagnostics API or kept internal. Deferred: it is an API-surface question with no effect on the specs or the task breakdown.
