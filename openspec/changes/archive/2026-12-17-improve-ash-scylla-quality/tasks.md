# Tasks

## 1. Characterization baseline

- [x] 1.1 Add characterization tests for supported QueryBuilder filter shapes — Ash operator/function structs, legacy maps, raw values, `%{value: _}` expressions, IN, LIKE, null checks, collection operators, boolean nesting, fragments, and unsupported operators — and verify the targeted query tests pass before refactoring `filter_to_cql`.
- [x] 1.2 Record a reproducible QueryBuilder benchmark baseline using the existing Benchee scenarios in `benchmarks/performance_bench.exs` and verify the console/HTML output identifies the baseline commit and each query-building scenario.

## 2. QueryBuilder consolidation

- [x] 2.1 Normalize supported filter shapes into one canonical representation and remove the duplicated `contains` clause and duplicated function-shape clauses in `lib/ash_scylla/data_layer/query_builder.ex`, verifying targeted query tests pass with unchanged CQL and parameters for supported shapes.
- [x] 2.2 Replace the duplicated raw/expression operator lookup and unsupported-operator error construction with one shared helper, verifying characterization tests still pass and Credo no longer reports the QueryBuilder duplicated blocks.
- [x] 2.3 Update QueryBuilder documentation/examples if internal dispatch descriptions changed, verifying public `filter_to_cql` examples and documented behavior still match the characterization tests.

## 3. Keyset and type contracts

- [x] 3.1 Add direct behavioral tests for `AshScylla.DataLayer.Keyset` covering valid after/before cursors, first-page requests, malformed cursors, invalid direction/sort shapes, unsupported layouts, and partition restriction, verifying the new tests expose current behavior before the fix.
- [x] 3.2 Correct keyset cursor decoding and clause construction at the Ash boundary, define or reference the actual `AshScylla.Error` type, and verify the keyset tests pass without Dialyzer keyset invalid-contract, no-return, unused-function, or unknown-type warnings.
- [x] 3.3 Correct inaccurate Ash callback and return specifications in `AshScylla.DataLayer` and its immediate helpers, including destroy options, combination queries, aggregate/calculation additions, and schema planning, verifying related unit tests pass and Dialyzer reports no callback or extra-range mismatch for those functions.
- [x] 3.4 Triage remaining production Dialyzer warnings by category — contract supertype, unmatched return, pattern coverage, impossible calls, and unreachable clauses — across data-layer, search, migration, Mix task, connection, cache, extension, and release modules, verifying `mix dialyzer` exits 0 without a broad suppression file.

## 4. Search fetching completeness and performance

- [x] 4.1 Add planner tests with an instrumented fake repository covering candidate sets larger than one chunk, prepared multi-page results, bounded in-flight fetches, candidate-fetch fallback, and prepared-page failure, verifying the tests describe the delta-spec behavior.
- [x] 4.2 Fetch candidate chunks through the existing bounded-concurrency mechanism and accumulate prepared pages without repeatedly concatenating the accumulated prefix, verifying planner/search tests pass and the instrumented repository observes no more than the configured concurrency in flight.
- [x] 4.3 Compare post-change planner and QueryBuilder benchmark results with the baseline from task 1.2, verifying result equivalence in tests and documenting any scenario that is slower beyond benchmark noise before retaining the optimization.

## 5. Test initialization and coverage

- [x] 5.1 Remove duplicated `Code.require_file` loading of Mix-compiled `test/support` modules from `test/test_helper.exs` and scope domain-validation suppression to the intentional fallback test resource, verifying a clean unit-test run starts without support-module redefinition or domain-inclusion warnings.
- [x] 5.2 Remove `test/tmp_probe_test.exs` and convert any still-relevant multitenancy/keyspace probe findings into assertion-based regression tests, verifying the targeted tests pass and no print-only probe test remains.
- [x] 5.3 Remove actionable compiler warnings from checked-in tests and support files, including unused variables/imports/helpers/module attributes and `try` clause ordering, verifying a unit-test run reports no warnings originating from checked-in repository test sources.
- [x] 5.4 Exclude only test-fixture modules from coverage in `mix.exs` and close production gaps in keyset and search planning with the behavioral tests from tasks 3.1 and 4.1, verifying `mix test --cover` exits 0 at or above the 85% threshold.

## 6. Lint, CI, and documentation gates

- [x] 6.1 Resolve remaining strict Credo findings by fixing production duplication and scoping the low-value nested-module alias check away from tests without weakening production checks, verifying `mix credo --strict` exits 0.
- [x] 6.2 Remove the duplicated Dialyzer-only Quality Checks CI job and include Elixir/OTP versions in Dialyzer PLT and compiled-artifact cache keys in `.github/workflows/ci.yml`, verifying the workflow parses and contains exactly one Dialyzer execution path.
- [x] 6.3 Update `guides/DEV_GUIDE.md` or README development instructions if test initialization, coverage, Credo, Dialyzer, or CI commands changed, verifying every documented command in those sections matches `mix.exs` aliases.

## 7. Final verification

- [x] 7.1 Run `mix format --check-formatted` and `mix compile --force --warnings-as-errors`, verifying both commands exit 0.
- [x] 7.2 Run `mix test.ci`, verifying strict Credo passes and the unit suite reaches ExUnit and passes rather than stopping at lint.
- [x] 7.3 Run `mix dialyzer` and `mix test --cover`, verifying both exit 0 and coverage remains at or above 85%.
- [x] 7.4 Run `mix test.integration.required` against provisioned ScyllaDB, verifying database-backed data-layer, tenant, migration, pagination, and search tests pass; if no database can be provisioned in the execution environment, record that integration verification was not performed instead of marking it verified.
