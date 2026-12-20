# Design

## Context

See `proposal.md` - Why for motivation.

- Baseline on this checkout: `mix test --cover` → 3,055 tests passed, 340 excluded, **87.10% total** against an 85% threshold configured in `mix.exs` (`test_coverage.summary.threshold`). Only test-fixture modules are excluded, so the number already reflects production code.
- The HTML report written to `cover/` marks every uncovered line, so gap-closing work can be targeted per module and per function instead of guessed.
- The suite already has the conventions this change should reuse:
  - scripted fake repositories backed by an Agent (`test/unit/data_layer/data_layer_fake_repo_test.exs`);
  - hermetic connection tests against an unreachable node (`test/unit/connection/connection_offline_test.exs`) that exercise error paths fast;
  - a meta-test that enforces the unit/integration tagging convention (`test/unit/test_tagging_convention_test.exs`);
  - integration tests tagged `@moduletag :integration` and skipped with a named reason when no database is reachable.
- `stream_data` is already vendored in `deps/` (transitive through Ash) and present in `mix.lock`, but is not a declared dependency.
- Coverage summary is line-weighted, so the total is dominated by the large modules: `DataLayer` (860 executable lines), `QueryBuilder` (400), `MigrationGenerator` (306), `Search.Query.Planner` (279), `Connection` (278).

## Goals / Non-Goals

**Goals:**

- Unit coverage of at least 95% on the existing gate command, with the `mix.exs` threshold raised to match.
- Combined unit+integration coverage verified at least as high against a real ScyllaDB.
- Regression tests that fail when a fixed defect is reintroduced.
- Heavy tests that exercise scale rather than single-edge cases.
- A reviewed suite with no test that cannot fail, no duplicate-only scenarios, and no unnamed skips.

**Non-Goals:**

- 100% coverage or an arbitrary per-module floor. Some branches are only reachable with a database, and the combined run is what proves those.
- Refactoring production code to make it more testable. Tests adapt to the current seams; a production change is only made when a test exposes a real defect, and then it is minimal and pinned by that test.
- New integration infrastructure (new containers, new CI services) or new runtime dependencies.

## Decisions

### Keep the unit run as the enforced gate, verify combined coverage separately

The unit run needs no database, so it can gate every local run and the CI unit job. The combined run needs ScyllaDB and is verified once against a real database, recorded either with its number or as "not verified" with the reason. *Alternative considered:* a single gate on the combined run - rejected because it cannot run everywhere and would make the gate unenforceable in the unit job.

### Raise the threshold last

The threshold is 85 today and the suite is at 87.1. Raising it to 95 before the gaps are closed would fail every intermediate run and block CI. The gap-closing tasks land first; the threshold change is one of the final tasks, verified by a passing `mix test --cover`.

### Target by absolute uncovered lines, then by module percentage

The total is line-weighted, so the plan starts with the modules holding the most uncovered lines: `Mix.Tasks.AshScylla.Reset` (140), `DataLayer` (129), `MigrationGenerator` (49), `Connection` (47), `DataLayer.Dsl` (45), `Search.Query.Planner` (44), `QueryBuilder` (38), `Keyset` (24), `DataLayer.Aggregates` (21), `AshScylla` (20), `Setup`/`Migrate` (27), `SchemaMigration` (16), `ResourceGenerator` (15), `FilterValidator` (14), `MixHelpers`/`PreparedStatementCache` (22), and the remaining modules with 1-10 each.

`Mix.Tasks.AshScylla.Reset` is the exception to "cover in the unit run": its uncovered lines are the successful database paths, and driving them without a database would require minute-long retry waits (`wait_for_keyspace_gone` sleeps 500 ms up to 120 times). Its hermetic branches are unit-tested; its database paths are covered by the integration suite and proven in the combined run.

### Reuse the existing seams instead of adding a mocking framework

Fake repositories, unreachable-node connections, `capture_io`, stub repo modules, and instrumented repos already exist in the suite. *Alternative considered:* adding Mox - rejected because the project has hand-written fakes that cover the same need, and a new test dependency changes the build for no new capability.

### Property-based tests only where an invariant is natural

`stream_data` is declared as a test-only dependency (already in `mix.lock`, no new resolution) and used for invariants where one example hides the edges: type round-trips, pagination token encode/decode, identifier quoting, and filter building determinism. Everything else stays example-based so failures remain readable.

### Heavy means volume, not just an edge case

Heavy tests extend the existing patterns: concurrent operations through the workload suite, multi-page reads against the `PagedReadRepo` (page size 5), large batches at and across chunk boundaries, deeply nested filters, large text payloads, and instrumented search fan-out that asserts the in-flight bound. Database-dependent heavy tests stay integration-tagged.

### Regression tests live next to the defect's existing file

The repository already has `data_layer_bug_fixes_test.exs`, `data_layer_bug_fixes_2_test.exs`, `schema_migration_regression_test.exs`, and `migration_test.exs`. New regression cases extend those files and are named after the fixed behavior. Each is checked with a revert protocol (temporarily undo the fix in a scratch copy and confirm the test fails) so a test that cannot fail is never committed.

## Risks / Trade-offs

- [Some branches are only reachable with a database] → Cover them in the integration suite and prove them in the combined run; do not force slow or fake database paths into the unit suite.
- [A 95% gate can be gamed with trivial assertions] → The "Tests assert observable behavior" requirement plus review; every added test asserts a behavior that can fail.
- [New tests may expose real defects] → Fix minimally and pin with the regression test; if a fix is not safe to make here, record the defect and do not assert the buggy behavior.
- [Heavy tests can be slow or flaky] → Bound concurrency and payload sizes, use timeouts, keep database-heavy cases integration-tagged.
- [Raising the threshold too early blocks CI] → Raise it only after the measured run is above 95%.
- [Line coverage can hide untested branches on covered lines] → Rely on behavioral assertions and the regression/heavy requirements, not line counts alone.
