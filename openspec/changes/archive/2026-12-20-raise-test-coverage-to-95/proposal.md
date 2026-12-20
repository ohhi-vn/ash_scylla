# Proposal

## Why

The suite is green (3,055 unit tests) but measures 87.10% line coverage against an 85% gate, and a dozen production modules sit below 90%: `Mix.Tasks.AshScylla.Reset` at 26.7%, `DataLayer.Keyset` at 76.0%, `DataLayer.Dsl` at 77.8%, `AshScylla` at 80.4%, `Mix.Tasks.AshScylla.Setup` at 82.8%, `Connection` at 83.1%, `DataLayer.Aggregates` and `DataLayer.Resolution` at 83.9%, `MigrationGenerator` at 84.0%, `Search.Query.Planner` at 84.2%, `DataLayer` at 85.0% and `MixHelpers` at 85.5%. Uncovered lines cluster in error handling, retries, and defensive branches - the paths that break in production - and the suite has no explicit regression case per fixed defect and few scenarios that exercise behavior at scale. The target is at least 95% coverage, enforced on the unit suite and verified again on the combined unit+integration run against a real ScyllaDB.

## What Changes

- Raise the coverage gate in `mix.exs` from 85% to 95%, keeping only test-fixture modules excluded so the number reflects production code, and enforce the gate in CI instead of relying on a local command.
- Close the coverage gap in the weakest production modules with behavioral tests, module by module, until the unit run reports at least 95%: `Mix.Tasks.AshScylla.Reset`, `DataLayer.Keyset`, `DataLayer.Dsl`, `AshScylla`, `Mix.Tasks.AshScylla.Setup`, `Connection`, `DataLayer.Aggregates`, `DataLayer.Resolution`, `MigrationGenerator`, `Search.Query.Planner`, `DataLayer`, `MixHelpers`, `PreparedStatementCache`, `ResourceGenerator`, `Search.Query.Parser`, `DataLayer.SchemaMigration`, `Mix.Tasks.AshScylla.Migrate`, `Search`, `DataLayer.FilterValidator`, `DataLayer.QueryBuilder`, `Error.ScyllaError`, and every remaining production module below 95%.
- Add heavy scenario tests that only fail at scale: concurrent writers and readers, results spanning several server pages, large batches and bulk creates, statement timeouts, deeply nested filters and boolean expressions, large text payloads, and bounded search fan-out.
- Add regression tests pinned to previously fixed defects, one per defect where behavior can regress, reusing the existing bug-fix and regression test files and extending them rather than duplicating scenarios.
- Review the existing suite for weak tests - duplicated scenarios, assertions that cannot fail, print-only diagnostics, stale skips - and strengthen or remove them.
- Add a combined coverage command (unit + integration) and verify the combined run is at least 95% against a real ScyllaDB, recording the result or the reason it could not be verified.
- No intended production behavior change. If a new test exposes a defect, the defect is fixed minimally and pinned by that test rather than papered over with an assertion that matches the bug.

## Capabilities

### New Capabilities

None. The change strengthens the existing test contract rather than introducing a new product capability.

### Modified Capabilities

- `integration-test-suite`: the coverage requirement moves from an 85% unit gate to a 95% unit gate enforced in CI, with a combined unit+integration verification, per-module expectations for production modules, regression tests for fixed defects, heavy scenario coverage, and a suite-quality review that removes weak tests.

## Impact

- Affected configuration and infrastructure: `mix.exs` (coverage threshold and combined coverage alias), `.github/workflows/ci.yml` (coverage step), `test/**` (new and strengthened tests, support helpers where needed).
- No public API, resource DSL, repository configuration, database schema, or runtime dependency changes. `stream_data` is already in `mix.lock` through Ash and may be added as a test-only dependency if property-based heavy tests are used.
- The unit coverage gate must pass without a database; combined coverage verification requires a reachable ScyllaDB and is recorded as not verified when none is available.
