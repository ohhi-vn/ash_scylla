# Design

## Context

This design follows `proposal.md` and the delta specs. The current baseline is mixed: formatting passes, library compilation with warnings-as-errors passes, and the unit suite passes with 2,889 tests and 328 integration tests excluded. Against that green functional baseline, `mix test.ci` stops with 166 Credo findings before tests run, `mix dialyzer` exits with status 2, coverage reports 84.95% against an 85% gate, and test startup emits repeated module-redefinition warnings.

The concrete production duplication is in `AshScylla.DataLayer.QueryBuilder`: the unsupported-operator lookup and error text are duplicated in the raw and expression translation paths, and two identical `contains` function clauses exist in different filter-shape sections. Dialyzer identifies inaccurate Ash callback specifications, impossible error ranges, an Ash keyset decoding contract mismatch, an unknown error type, and several unreachable or unmatched-return patterns. In search, `AshScylla.Search.Query.Planner` already uses bounded concurrency for terms and shards, but candidate chunks are fetched sequentially and prepared paging appends each page to an accumulated list.

Compatibility is the controlling constraint: public modules, function arities, return tuples, resource DSL, repository options, generated CQL for supported shapes, migration filenames, persisted schema, and ranking semantics remain unchanged unless an existing supported shape is demonstrably producing the wrong result.

## Goals / Non-Goals

**Goals:**

- Make QueryBuilder filter translation have one normalization path and one operator-resolution path without changing supported CQL or parameters.
- Correct Dialyzer-visible type contracts and the keyset decoding boundary while preserving successful runtime behavior.
- Keep search concurrency bounded and make candidate and prepared-page fetching avoid sequential chunk bottlenecks and repeated list concatenation.
- Make test initialization load each support module once, remove diagnostic-only tests, and measure coverage over production modules.
- Restore Credo, Dialyzer, coverage, and CI as gates that execute the checks they claim to execute.

**Non-Goals:**

- No public API removal, renamed DSL option, changed return tuple, new dependency, database schema change, or migration-format change.
- No wholesale rewrite of `AshScylla.DataLayer`, connection handling, migrations, or search ranking.
- No mass alias-only rewrite of tests to satisfy a low-value lint suggestion.
- No broad Dialyzer suppression file used to hide production-contract defects.

## Decisions

### Normalize filter shapes before translation

QueryBuilder will first convert supported Ash function/operator/map shapes into one canonical internal filter representation, then dispatch once to raw-value, expression, IN, LIKE, null, collection, and boolean translation. Operator-to-CQL lookup and the unsupported-operator error will be implemented in a single helper called by both raw and expression paths. The unreachable duplicate `contains` clause will be removed.

This is preferred over merely deleting the two Credo-flagged blocks because the same shape-normalization duplication is the reason the blocks exist. Keeping two dispatchers with a shared lookup would be smaller, but would retain divergent handling for new Ash shapes. Public `filter_to_cql/1` and `filter_to_cql/3` behavior and error raising for unsupported operators remain the compatibility contract, verified with characterization cases for every supported filter shape before and after the change.

### Fix type contracts at their source

Ash callback specifications will be aligned with the installed Ash 3.33 `Ash.DataLayer` behaviour and with actual return values. In particular, `destroy_query/4` accepts Ash's options map rather than keyword options, `combination_of/3` receives Ash's combination collection rather than an `AshScylla.Query`, and functions that always return `{:ok, query}` will not declare an unreachable error tuple. The keyset decoder will validate direction and sort-pair shapes before invoking Ash's decoder and will use a spec-compliant query value; malformed user input will still produce Ash's invalid-keyset error rather than a contract crash.

When Dialyzer reports a broad contract supertype, the preferred fix is to narrow the specification to the implemented domain or remove the redundant specification. A Dialyxir ignore entry is allowed only for a demonstrated false positive with a code comment explaining why; it is not the default treatment for callback mismatches, unknown types, unreachable clauses, or calls Dialyzer proves cannot succeed.

### Bound search work without changing result construction

The planner will reuse its existing maximum fetch concurrency for candidate-chunk fetches and will accumulate prepared pages in a way that avoids repeatedly concatenating the full prefix. Fan-out shard fetches, term fetches, and candidate fetches will preserve ordered error reporting and the existing merge/intersection semantics. Candidate fetch failures continue to fall back to unrestricted term fetches; prepared-page failures remain errors rather than partial results.

This avoids a new scheduler or unbounded `Task.async_stream`. Existing fake-repository tests can observe maximum in-flight calls and statement counts, while integration tests verify equivalence against ScyllaDB.

### Use Mix compilation as the single test-support loader

`mix.exs` already includes `test/support` in `elixirc_paths(:test)`. Test helper initialization will stop requiring those same files again, keeping only runtime application-environment setup, ETS-table creation, database warmup, and `ExUnit.start/1`. The intentionally domain-less test resource will suppress only its domain-inclusion validation so its fallback-table purpose does not emit a domain warning. The print-only probe test will be removed; any behavior it exposed will be covered by assertion-based keyset/multitenancy tests.

This is preferred over removing `test/support` from `elixirc_paths` because compiled support modules are needed before protocol consolidation and test discovery. Keeping a second load path is the direct cause of redefinition warnings.

### Measure production coverage and raise it behaviorally

Coverage exclusions will be limited to modules defined solely as test fixtures under `test/support`, including generated `Inspect` implementations for those fixtures. Production gaps will be addressed with behavior tests, starting with `AshScylla.DataLayer.Keyset` (12.50% baseline) and `AshScylla.Search.Query.Planner` (69.59% baseline). Lowering the threshold or adding assertion-free tests to inflate coverage is not acceptable.

### Make lint and CI gates proportionate and singular

Production Credo duplication will be fixed in code. The pervasive nested-module alias suggestion will be scoped so chosen test-code style does not make the strict gate unactionable, while production checks remain strict; the exact Credo configuration mechanism will be verified against the installed Credo version during implementation. CI will keep one Dialyzer job, remove the duplicate job currently named Quality Checks that also runs Dialyzer, and include the job's Elixir and OTP versions in PLT cache keys.

## Risks / Trade-offs

- [Filter normalization changes an exotic Ash expression shape] → Add characterization tests over Ash structs, legacy maps, raw values, `%{value: _}` maps, functions, fragments, collections, IN lists, LIKE operators, and unsupported operators before refactoring; keep public filter entry points as the test surface.
- [Keyset decoder validation rejects a cursor Ash previously accepted] → Decode valid cursors produced by current and Ash-generated keysets in tests; only invalid direction/sort shapes are rejected before Ash decoding.
- [Parallel candidate chunks overload a repository or obscure the first error] → Reuse the existing fetch-concurrency bound, preserve ordered collection, and retain unrestricted fallback semantics from the delta spec.
- [Removing duplicate test loads changes protocol consolidation or domain discovery] → Verify from a clean `_build/test` directory, run the full unit suite, and check that domain-discovery and migration-generation tests still see the intended resources.
- [Coverage exclusions hide a production module] → Exclude by explicit test-fixture module patterns only, then inspect the production-module coverage table after the change.
- [Dialyzer cleanup becomes a speculative type rewrite] → Prioritize callback mismatches, invalid contracts, no-return functions, unknown types, and impossible calls; for benign supertype-only warnings, align or remove the specification without changing runtime behavior.

## Migration Plan

No schema or deployment migration is required. Implementation will land in reviewable stages: characterization tests and QueryBuilder consolidation; keyset and type-contract corrections; search fetching improvements; test-loading, coverage, Credo, and CI corrections. Each stage must keep the existing public entry points working so any stage can be reverted independently without a data migration or consumer change.

Final validation runs formatting, warning-free compilation, strict Credo, Dialyzer, unit tests with coverage, existing Benchee query-building benchmarks with reduced sample time for before/after comparison, and the required ScyllaDB integration suite (`mix test.integration.required`) wherever a ScyllaDB service is provisioned. If integration services are unavailable in a local environment, that limitation must be reported explicitly and the integration job remains the authoritative database check.

## Benchmark Comparison (Task 4.3)

Both suites ran on the same machine with the same dependency tree. The current
benchmark harnesses were copied into a pristine `cc043e2` tree so the only
difference was the library code. Raw logs and HTML reports are under the
gitignored `benchmarks/results/` directory.

QueryBuilder (median, `cc043e2` → change): `select_all` 12.96 → 12.33 µs,
`filter_eq` 1.00 → 1.00 µs, `filter_in` 1.42 → 1.42 µs, `filter_or`
13.67 → 13.54 µs, `select_complex` 33.58 → 31.88 µs. Every scenario is within
run-to-run noise (Benchee reported deviations of tens of percent on these
microbenchmarks); none is slower beyond noise.

Planner (median): `single rare term` 22.29 → 21.42 µs, `AND 3 mixed terms`
924.46 → 945.71 µs, `phrase (2 mid terms)` 5776.15 → 5788.73 µs, `AND + NOT`
8061.35 → 7826.92 µs, `OR frequent+mid+rare` 11961.79 → 11689.44 µs. The two
slightly slower scenarios are within the ±9–13% deviation Benchee reported, so
the candidate-chunk concurrency and prepared-page accumulation changes are
retained. Result equivalence is asserted by
`test/unit/search/query/planner_efficiency_test.exs` and the existing planner
suite.

## Integration Verification (Task 7.4)

`mix test.integration.required` was run against a locally provisioned
ScyllaDB 5.4 container (the version CI pins) at `127.0.0.1:9042`: 320 passed,
8 skipped, exit 0. An earlier run against ScyllaDB 6.2 failed on
counter-table creation ("Counters are not yet supported with tablets"), a
6.2-only restriction that does not affect the CI-pinned 5.4 service; the 5.4
run above is the authoritative result.

## Open Questions

None. The remaining implementation choices are local to the affected modules and do not change the specified behavior.
