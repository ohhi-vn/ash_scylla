# Regression inventory (task 5.1)

Sources: `CHANGELOG.md` (58 `### Fixed` entries across versions), `git log`, and the
`Bug N:` describes in the existing regression suites.

Existing regression suites:

- `test/unit/data_layer/data_layer_bug_fixes_test.exs` - Bugs 1-12
- `test/unit/data_layer/data_layer_bug_fixes_2_test.exs` - the 1.5.0 fixes
- `test/integration/schema_migration_regression_test.exs` - live-schema migrations
- `test/unit/migration/migration_test.exs` - migration rendering

## Located mappings

| Fix | Pinned by |
|---|---|
| 1.12.0 offset is refused | `test/integration/edge_cases/pagination_edges_test.exs`, `test/unit/security/data_layer_security_test.exs` |
| 1.12.0 SUM/AVG/MIN/MAX must name a field | `test/unit/data_layer/data_layer_grouped_aggregates_test.exs`, `test/unit/data_layer/data_layer_branch_coverage_test.exs` |
| 1.12.0 grouped aggregate read | `test/unit/data_layer/data_layer_grouped_aggregates_test.exs` |
| 1.12.0 malformed keyset cursor | `test/unit/data_layer/keyset_test.exs`, `test/integration/edge_cases/pagination_edges_test.exs` |
| 1.10.1 bulk_create with return_records? | `data_layer_bug_fixes_test.exs` (Bug 8) |
| 1.9.0 dangling search operators | `test/unit/search/query/parser_dangling_test.exs` |
| 1.9.0 migrate --migrations-only inverted | `test/mix/tasks/ash_scylla_migrate_test.exs` |
| 1.9.0 migrate --nodes ignored | `test/mix/tasks/ash_scylla_migrate_test.exs` |
| 1.9.0 SchemaLoader.discover on umbrellas | `test/unit/schema/schema_loader_discovery_test.exs` |
| 1.9.0 token/2 filter crash | `test/unit/query/filter_characterization_test.exs`, `test/unit/query/query_advanced_pipeline_test.exs` |
| 1.9.0 connection keyspace validation discarded | `test/unit/connection/connection_unit_test.exs`, `connection_offline_test.exs` |
| 1.8.0 mixed AND/OR filters | `test/unit/query/filter_characterization_test.exs` |
| 1.8.0 SELECT columns + aggregates | `test/unit/query/query_advanced_pipeline_test.exs` |
| 1.8.0 Ash filter function calls | `test/unit/query/query_builder_coverage_test.exs` |
| 1.6.2 raw Xandra errors wrapped by update/destroy/aggregate | `test/unit/data_layer/data_layer_fake_repo_test.exs` |
| 1.5.0 (all entries) | `data_layer_bug_fixes_2_test.exs` (the changelog records this) |
| 1.5.0 schema migrations read the live schema | `test/integration/schema_migration_regression_test.exs` |
| 0.13.0 allow_filtering skips the validator | `test/unit/security/data_layer_security_test.exs` |
| 0.13.0 offset raises instead of being dropped | `test/integration/edge_cases/pagination_edges_test.exs` |
| 0.13.0 ContainerEngine undefined in integration runs | fixed in this change (`test/support/container_engine.ex`); the integration suite now runs |

## Not located as a behavioral test

- 1.8.0 column-name extraction once per page (performance, no behavior change).
- 1.11.0 test-suite compilation with Ash >= 3.33, and eight stale search assertions (test-suite maintenance).
- 1.6.2 Credo `length/1` and `Logger.info` -> `debug` (style).
- 0.13.0 MaterializedView quoting, `schema_migration.ex` formatting, duplicate test clauses (covered indirectly by the MV and migration tests).

## Defects found and pinned during this change

- `MigrationGenerator.take_snapshots/1` crashed on a struct passed back to
  `generate/1` - `migration_generator_diff_test.exs`.
- Removed attributes were never rendered and then crashed on their atom
  attributes - `migration_generator_diff_test.exs`.
- A read silently returned the first server page when the repo module had not
  been loaded yet (`function_exported?/3` without `Code.ensure_loaded?/1`) -
  `test/integration/edge_cases/concurrency_and_timeouts_test.exs`.
- `Test.ContainerEngine.reachable?/0` compared command output to `0` instead of
  the exit status, so database-backed tests always skipped - the integration
  suite itself is the regression.
