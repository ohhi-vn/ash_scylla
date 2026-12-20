# Proposal

## Why

AshScylla has substantial feature and unit-test coverage, but its implementation and development gates have accumulated structural risk. CQL construction contains duplicated operator/filter logic, `mix test.ci` currently stops on 166 Credo findings before running tests, Dialyzer exits with status 2, test startup redefines many support modules, and coverage is 84.95% against an 85% threshold. A compatibility-preserving refactor is needed now to correct confirmed data-layer and ScyllaDB edge cases, reduce the cost of future changes, and make a green build a trustworthy signal.

## What Changes

- Preserve existing public function signatures, return shapes, resource DSL, repository configuration, database schema, and supported Ash behavior; no breaking API or migration changes.
- Consolidate duplicated CQL operator and filter construction, and align read/write execution paths so validation, filtering, sorting, pagination, tenant isolation, and explicit unsupported-operation errors remain consistent.
- Fix confirmed correctness and ScyllaDB/Cassandra compatibility defects with focused regression tests before extracting or simplifying the affected internals.
- Improve query-building, paging, statement-reuse, batch, and search hot paths using before/after measurements; remove avoidable queries and unbounded work without changing query results or ranking semantics.
- Reduce duplication, excessive complexity, dead code, and unclear module boundaries across the data layer, connection/repository helpers, migrations, and search internals while retaining existing public entry points as compatible delegates where needed.
- Repair test initialization so support modules load once, remove the committed diagnostic probe and unused test code, eliminate actionable test warnings, and add focused coverage for keyset pagination and search planning.
- Make static analysis strict but actionable by addressing production duplication and removing low-value lint noise, correct inaccurate callback and function type contracts so Dialyzer passes, restore the 85% coverage gate with meaningful behavioral tests and support-fixture exclusions, and remove duplicated CI work while correcting dependency and PLT cache keys.
- Validate the result with formatting, warning-free compilation, Credo, Dialyzer, unit tests, coverage, and the real ScyllaDB integration suite; document any check that cannot be run locally rather than treating it as verified.

## Capabilities

### New Capabilities

None. The refactor reuses the existing data-layer, search, testing, and build-quality contracts rather than introducing a new product capability.

### Modified Capabilities

- `search-query-latency`: Preserve search results and ranking while bounding concurrent work and keeping paged posting fetches complete and efficient.
- `integration-test-suite`: Require deterministic test initialization, durable behavioral tests rather than diagnostic probes, and meaningful coverage measurement that satisfies the project's gate.
- `warning-free-build`: Extend the build-quality contract so test support and tests do not introduce actionable compiler warnings, type contracts accurately describe Ash callbacks and public returns, and strict static analysis remains an effective gate.

## Impact

- Affected implementation areas include `lib/ash_scylla/data_layer.ex`, `lib/ash_scylla/data_layer/`, connection/repository and prepared-statement helpers, migration helpers, and `lib/ash_scylla/search/`.
- Affected development infrastructure includes `test/test_helper.exs`, test support fixtures, keyset/search/CI tests, `mix.exs`, `.credo.exs`, and `.github/workflows/ci.yml`.
- Existing public APIs, resource declarations, persisted data, generated migration filenames, and supported runtime dependencies remain compatible. Internal modules may gain narrower helper interfaces, but existing public entry points will not be removed or given incompatible return values.
- Database-backed verification is required for query, tenant, migration, and search changes. The local planning baseline ran 2,889 unit tests successfully with 328 integration tests excluded because no container engine was available; this is a verification limitation, not evidence that integration behavior is correct.
