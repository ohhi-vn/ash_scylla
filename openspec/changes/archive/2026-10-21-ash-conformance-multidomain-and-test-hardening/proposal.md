# Proposal

## Why

`ash_scylla` advertises broad Ash Framework support through `AshScylla.DataLayer.can?/2`, but an audit of the implementation found that several advertised features are missing, mis-signatured, or silently wrong: a read with an expression calculation crashes with `UndefinedFunctionError`, `changeset.filter` is never applied on update/destroy so optimistic locking is not enforced, `SELECT DISTINCT` is never emitted, unrecognised filter operators degrade to `=` instead of erroring, keyset pagination is a no-op, and reads are silently truncated at a single Xandra page. Alongside this, multi-domain and multi-tenant deployments are only partly wired (the tenant never reaches the CQL, repo-level `disable_lwt?` is ignored, 14 of 25 `scylla` DSL options are inert), and the test suite gives false confidence — 232 integration tests never run in CI, DB-backed tests log a warning and still "pass" when no database is reachable (160 occurrences across 14 files), and 74 hermetic tests are mis-tagged `:integration` so they are excluded from the default `mix test`.

The result is that a real multi-domain application built on this library hits runtime failures and silently incorrect results, and the regression suite cannot catch them. This change closes the Ash contract, makes domain/tenant scoping actually work, and makes the test suite honest and enforced.

## What Changes

### Ash Framework conformance (correctness)

- Implement the missing `add_calculation/4` and `add_calculations/3` callbacks and correct the `calculate/3` signature to Ash's `calculate(resource, exprs, context)` contract, so reads that include expression calculations execute instead of raising.
- Apply `changeset.filter` to the `WHERE` clause of non-atomic `update` and `destroy`, so `optimistic_lock` changes and filter-based policies are enforced rather than silently dropped.
- Emit real `SELECT DISTINCT` instead of storing the distinct columns in `Query.select`.
- Stop silently coercing unrecognised filter operators to `=`; raise an explicit `AshScylla.Error` naming the unsupported operator, and narrow `can?({:filter_expr, _})` so Ash does not offer unsupported filter shapes.
- Implement keyset pagination end-to-end (`Query.keyset` is currently never populated, so `after`/`before` cursors are ignored and pages repeat or skip) and make `Ash.Query.offset/2` either honoured or explicitly rejected rather than silently ignored.
- Drain all Xandra pages in the read path instead of returning only the first page, so reads larger than one page are no longer silently truncated.
- Make aggregate execution non-N+1 where the query allows it, support `GROUP BY` in the aggregate path, and resolve `SUM`/`AVG`/`MIN`/`MAX` against a concrete field instead of emitting invalid `SUM(*)`.
- Honour the `Ash.bulk_create` options the data layer currently drops (`upsert?`, `upsert_keys`, `upsert_condition`, `return_skipped_upsert?`, `identity`, `tenant`) and honour the `identity` argument passed to `upsert/4`.
- Report unsupported features honestly in `can?/2` rather than returning `true` for capabilities that are only partially implemented (for example `{:aggregate_relationship, _}` for `has_many`/`many_to_many`).

### Multi-domain and complex-application support

- Make the domain argument meaningful in `resource_to_query/2` and make keyspace/table resolution domain-aware end-to-end, so two domains can host same-named resources with independent tables.
- Propagate the Ash tenant into the generated CQL so `:context` and `:attribute` multitenancy strategies actually isolate rows, and support keyspace-per-tenant selection for multi-tenant deployments.
- Honour repo-level `disable_lwt?` and `disable_atomic_actions?` configuration, which are currently read by nothing.
- Make the documented `scylla` DSL options functional (`identity`, `pagination`, `per_action_consistency`, `multitenancy`, `aggregate`, `calculation`, `description`, `preparation`, `change`, `validation`, `pipeline`, `relationship`, `code_interface`), and add a way to declare a clustering key distinct from a composite partition key so composite primary keys are not forced into a single composite partition key.
- Add cross-domain migration generation and execution coverage so `mix ash_scylla.generate_migrations` and `mix ash_scylla.migrate` work for an app with several domains and several repos.

### Test-suite hardening and edge cases

- Add a ScyllaDB service container to GitHub Actions and run the integration suite in CI, so the 232 currently-unverified integration tests are actually executed.
- Replace the silent "log a warning and pass" behaviour (160 occurrences across 14 integration files) with an explicit, visible skip that is reported by ExUnit, and make the DB-backed multi-domain tests real instead of no-ops in the container path.
- Fix the mis-tagged hermetic tests (`unit/types/type_conversion_test.exs`, `unit/types/atom_type_roundtrip_test.exs`, `unit/connection/connection_test.exs`, `integration/bulk_create_chunking_integration_test.exs`, `integration/filter_rejection_integration_test.exs`) so they run in the default `mix test`, and delete the placeholder `basic_integration_test.exs`.
- Add edge-case coverage for the gaps the audit found: empty result sets, `NULL` inside collections, empty `LIST`/`MAP` round-trips, Unicode and single-quote payloads through the data layer, pagination past the last page, duplicate-key and missing-required-column failures surfaced as `AshScylla.Error`, real query timeouts, concurrent writes against a live database, TTL behaviour on update, tenant isolation, and two-domain/one-run migrations.

## Capabilities

### New Capabilities

- `ash-data-layer-conformance`: The contract between the Ash Framework and the data layer — every capability advertised through `can?/2` is implemented and behaves per Ash semantics, unsupported shapes fail loudly rather than silently, and calculation, aggregate, filter, distinct, pagination, bulk and upsert paths are correct.
- `scylla-resource-dsl`: The `scylla` resource DSL as the declaration of physical table shape and per-resource execution policy — every documented option is honoured, and partition key versus clustering key can be declared explicitly.
- `multi-domain-support`: Running several Ash domains (and several repos and tenants) in one application — domain-aware resource binding, keyspace isolation, tenant isolation, and cross-domain migration generation and execution.
- `integration-test-suite`: The repository's test contract — CI provisions a real ScyllaDB and runs the integration suite, unreachable-database tests are explicitly reported as skipped rather than silently passing, test tagging matches whether a database is required, and edge-case coverage exists for the audited gaps.

### Modified Capabilities

(none — the project has no existing specs covering the data layer, the resource DSL, multi-domain behaviour, or the test suite; `search-migrations` and `search-query-latency` are unaffected)

## Impact

- **Code:** `lib/ash_scylla/data_layer.ex` (calculation callbacks, changeset filters, distinct, keyset, offset, page draining, aggregate execution, bulk/upsert options, tenant propagation, `can?/2` accuracy), `lib/ash_scylla/data_layer/query_builder.ex` (operator fidelity, keyset clause, distinct/aggregate select clauses), `lib/ash_scylla/data_layer/dsl.ex` (functional DSL options, clustering key declaration), `lib/ash_scylla/data_layer/types.ex` and `lib/ash_scylla/data_layer/filter_validator.ex` (type map consolidation, wiring the unused validators), `lib/ash_scylla/query.ex` (keyset/tenant fields), `lib/ash_scylla/connection.ex` (multi-page reads), `lib/ash_scylla/repo.ex` (`disable_lwt?`/`disable_atomic_actions?`), `lib/ash_scylla/migration_generator.ex` and `lib/ash_scylla/mix_helpers.ex` (cross-domain migrations, clustering key DDL).
- **API:** `AshScylla.DataLayer.can?/2` returns more conservative values for partially supported features; `calculate/3` gains Ash's real signature; new `scylla` DSL options for clustering key, identity and per-action consistency; the `scylla` DSL options that were previously inert become meaningful. Error types gain explicit unsupported-operator and unsupported-feature variants.
- **Compatibility:** Reads that previously returned only the first Xandra page now return every page, so results are correct but larger — applications that relied on truncation will see more rows. `can?/2` returning `false` for partially supported features means Ash will refuse those query shapes instead of attempting them, so applications relying on the silent `=` fallback or on unsupported aggregate shapes will surface an explicit error. The `scylla` DSL keeps its existing syntax; new options are additive.
- **Tests and CI:** a new GitHub Actions job provisions a ScyllaDB service and runs the integration suite; the default `mix test` now includes the previously mis-tagged hermetic tests.
- **Dependencies:** none added. The CI job uses the existing `scylladb/scylla:5.4` image already used by the container test harness.
