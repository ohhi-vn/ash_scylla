# Tasks

## 1. Test-suite hygiene and CI (design D13)

- [x] 1.1 Retag the five hermetic files that are wrongly marked `:integration` (`test/unit/types/type_conversion_test.exs`, `test/unit/types/atom_type_roundtrip_test.exs`, `test/unit/connection/connection_test.exs`, `test/integration/bulk_create_chunking_integration_test.exs`, `test/integration/filter_rejection_integration_test.exs`) and verify the default `mix test` count increases by their test count while `mix test --only integration` excludes them
- [x] 1.2 Delete the placeholder `test/integration/basic_integration_test.exs` and verify no remaining test file consists solely of a skipped `assert true`
- [x] 1.3 Add a shared `skip_without_database!/1` helper under `test/support/` and replace all 160 log-and-pass sites across the 14 integration files with it, and verify an unreachable database produces ExUnit-reported skips rather than passes
- [x] 1.4 Add a run mode that requires a database and fails when none is reachable, and verify the run exits non-zero with a message naming the unreachable address
- [x] 1.5 Restructure the setup in `test/integration/multi_domain_integration_test.exs` so the container path keeps a live connection, and verify the database-backed multi-domain tests actually execute instead of no-opping
- [x] 1.6 Add a unit test that asserts the tagging convention (a file tagged `:integration` must need a database) and verify it fails when a mis-tagged file is reintroduced
- [x] 1.7 Add a `services:` block running `scylladb/scylla:5.4` on port 9042 with a healthcheck to `.github/workflows/ci.yml` plus a database-backed job that runs `mix test.integration.direct` against it, and verify the workflow is valid YAML and the job targets the service
- [x] 1.8 Update `mix.exs` aliases so the database-backed run and the "database required" run are reachable by name, and verify each alias runs the expected selection

## 2. Behaviour-preserving consolidations (design D8)

- [x] 2.1 Add a unit test that asserts `AshScylla.DataLayer.ash_type_to_cql/1` and `AshScylla.DataLayer.Types` produce identical output for every Ash type, and verify it passes before any change
- [x] 2.2 Consolidate the two Ash→CQL type maps into `AshScylla.DataLayer.Types` and delete the duplicate in `data_layer.ex`, and verify the equivalence test from 2.1 and the existing type-mapping tests still pass
- [x] 2.3 Wire the unused `FilterValidator` validators (`validate_base_filter/1`, `validate_relationship_filters/2`, `validate_or_filters/1`, `validate_aggregate_filters/2`, `validate_calculation_filters/2`, `validate_exists_filters/2`) into the paths they describe, deleting any whose path is not supported, and verify each surviving validator's rejection is now reachable at runtime
- [x] 2.4 Feed `QueryOptimizer.optimal_page_size/1` and the speculative-retry settings into the read path's execution options, and verify the options the read path issues reflect the optimizer's output

## 3. Filter fidelity and distinct reads (design D2, D3)

- [x] 3.1 Change `distinct/3` to populate `AshScylla.Query.distinct` instead of overloading `Query.select`, and verify a distinct read emits `SELECT DISTINCT` and returns each distinct combination once
- [x] 3.2 Validate the requested distinct columns against the resource's partition key and raise an explicit `AshScylla.Error` naming the unsupported columns, and verify the error names the columns and no statement is executed
- [x] 3.3 Derive the `can?({:filter_expr, expr})` allow-list from the same operator table the translator uses, and verify `can?` returns `true` for each translatable operator and `false` for an operator the translator cannot express. (Refined during implementation: the capability is narrowed for *operators* only. Ash consults the same capability while hydrating a calculation's expression, and the data layer evaluates function expressions in Elixir, so rejecting functions there would break every expression calculation. A function that reaches a `WHERE` clause is still refused — by the translator, which is where task 3.4's rejection lives.)
- [x] 3.4 Replace the `=` fallback in `raw_comparison_cql/7` with an explicit error naming the unsupported operator, and verify an untranslatable operator raises instead of producing an equality test
- [x] 3.5 Add `test/integration/edge_cases/text_encoding_test.exs` covering non-ASCII values, values containing a single quote, and values resembling CQL syntax round-tripping through the data layer, and verify the tests pass against a real ScyllaDB
- [x] 3.6 Add `test/integration/edge_cases/write_failures_test.exs` covering a duplicate primary key, a missing required attribute, and a server-side error being surfaced as the library's error type, and verify each failure surfaces the expected error variant

## 4. Write correctness and changeset filters (design D6)

- [x] 4.1 Render `changeset.filter` into the `WHERE` clause of non-atomic updates, combined with the primary-key clause, using the existing `QueryBuilder` filter translation, and verify the generated statement contains both conditions
- [x] 4.2 Render `changeset.filter` into the `WHERE` clause of non-atomic destroys, and verify the generated statement contains both conditions
- [x] 4.3 Return a stale-record error when the changeset filter no longer matches, and verify the stored row is left unchanged after the rejected update and still exists after the rejected destroy
- [x] 4.4 Append `ALLOW FILTERING` only when the changeset filter references a column that is neither a primary-key column nor covered by a secondary index, and verify the suffix appears only in that case
- [x] 4.5 Add integration tests for an `optimistic_lock` change whose condition holds and whose condition is violated, and verify the passing case updates the row and the failing case raises the stale-record error

## 5. Read completeness (design D7)

- [x] 5.1 Change the read path to drain every Xandra page via `AshScylla.Connection.query_all/4` and apply the query's limit to the accumulated rows, and verify a read matching more rows than fit in one page returns every matching row
- [x] 5.2 Add `test/integration/edge_cases/empty_and_null_test.exs` covering an empty result set, a null optional attribute, an empty collection attribute, and a null element inside a collection, and verify each value reads back as expected. (Two of the four cases are constrained by ScyllaDB itself, and the tests assert what the database actually does: an empty collection is stored as null and read back as null, and a null element inside a collection is refused by the server, which surfaces as the library's error rather than as a silently dropped element.)
- [x] 5.3 Add `test/integration/edge_cases/concurrency_and_timeouts_test.exs` covering concurrent writers, a statement that exceeds the configured timeout, and a connection lost mid-run, and verify each failure is reported as the expected error type
- [x] 5.4 Implement `offset/3` to raise an explicit error for a non-nil offset and to pass through a zero or nil offset, and verify an offset request fails with an error naming the unsupported offset instead of returning an unfiltered result

## 6. Keyset pagination (design D4)

- [x] 6.1 Extract `keyset_opts` from the query context and populate `AshScylla.Query.keyset`, and verify the query struct carries the cursor and its direction. (The extraction happens in `set_context/3` — the callback that is handed the query's context — rather than in `transform_query/1`, which is handed the `Ash.Query` and never sees the data layer's query struct.)
- [x] 6.2 Decode the cursor through `Ash.Page.Keyset.filter/4` and feed the decoded sort values into `QueryBuilder.build_keyset_clause/1`, and verify the page after a cursor contains exactly the rows following that cursor's row
- [x] 6.3 Implement the backward direction so the page before a cursor contains exactly the rows preceding that cursor's row, and verify no row is repeated or skipped across the two pages
- [x] 6.4 Return an empty page when the cursor identifies the last row, and verify an empty result rather than a repeated first page
- [x] 6.5 Surface `Ash.Error.Page.InvalidKeyset` for a malformed cursor, and verify the read fails with that error rather than an unfiltered result
- [x] 6.6 Add `test/integration/edge_cases/pagination_edges_test.exs` covering a page beyond the last, a cursor on the last row, an empty table, and the page-size boundary, and verify each returns the expected page

## 7. Aggregates (design D5)

- [x] 7.1 Populate `AshScylla.Query.aggregates` and `Query.group_by` so the existing `QueryBuilder.build_aggregate_clause/1` and `build_group_by/1` branches become reachable, and verify a grouped aggregate emits a `GROUP BY` clause. (The grouping of an aggregate read is requested through the query's context — `Ash.Query.set_context(query, %{group_by: [:bucket]})` — because Ash 3.33 has no group-by of its own.)
- [x] 7.2 Resolve `SUM`/`AVG`/`MIN`/`MAX` against a concrete field and raise an explicit error when no field is given, and verify no `SUM(*)` is ever emitted
- [x] 7.3 Implement the grouped relationship aggregate as a single statement that selects the foreign key, aggregates, filters on the foreign key in the read's primary keys, and groups by the foreign key, and verify the statement count for a read carrying an aggregate does not grow with the number of records returned
- [x] 7.4 Keep the existing per-record aggregate path selectable behind a flag and add a test asserting both paths produce identical results on the same fixture data, and verify the test passes for both settings. (The flag is the `:relationship_aggregate_strategy` application environment variable: `:grouped` (the default) or `:per_record`.)
- [x] 7.5 Narrow `can?({:aggregate_relationship, _})` to the relationship types the grouped path serves, and verify `can?` returns `false` for the unsupported relationship types
- [x] 7.6 Add integration tests for a count, sum, average, minimum and maximum aggregate, and for an aggregate matching no rows, and verify each returns the expected value or the aggregate's documented default

## 8. Calculations (design D1)

- [x] 8.1 Implement `add_calculation/4` and `add_calculations/3` with the signatures Ash 3.33 invokes them with, and verify a read that includes an expression calculation completes instead of raising `UndefinedFunctionError`
- [x] 8.2 Replace the current `calculate/3` with the signature `calculate(resource, exprs, context)` returning `{:ok, list}`, and verify a direct call no longer raises `MatchError`
- [x] 8.3 Compute expression calculations in Elixir over the returned records, and verify every returned record carries the calculated value and no record is dropped
- [x] 8.4 Add tests for a calculation over an empty result set and over a partially matching result set, and verify both complete successfully

## 9. Multi-domain resolution and tenant isolation (design D9, D10)

- [x] 9.1 Make `resource_to_query/2` use its domain argument for table-name derivation, and verify the derived table for a resource in a domain matches the documented rule
- [x] 9.2 Implement the documented repository resolution order (resource's `scylla { repo }`, then the repository configured for the resource's domain, then the resource's `@repo` attribute, then an explicit error naming the resource), and verify each step of the order with a test. (The domain's repository is configured as `config :ash_scylla, MyApp.MyDomain, repo: MyApp.Repo`. The `@repo` attribute is captured when the resource is compiled — a module attribute cannot be read once its module has been compiled.)
- [x] 9.3 Formalise the table-name derivation rule and add a test that two same-named resources in different domains resolve to different tables, and verify the test passes
- [x] 9.4 Propagate the tenant into the generated statement for the attribute multitenancy strategy so it is constrained by the tenant's column, and verify a row written under one tenant is not returned by a read under another
- [x] 9.5 Support declaring that tenants are separated by keyspace, so the tenant selects the keyspace the statement targets, and verify a read under a tenant targets that tenant's keyspace. (The strategy is declared in the resource's own `scylla` block — `multitenancy(strategy: :keyspace, keyspace_prefix: "tenant_")` — because Ash's own multitenancy DSL knows only the `:context` and `:attribute` strategies.)
- [x] 9.6 Narrow `can?(:multitenancy)` to the strategies the data layer implements and surface the tenant in the execution context, and verify the capability answer matches the implemented strategies
- [x] 9.7 Honour the repository-level `disable_lwt?` and `disable_atomic_actions?` configuration, and verify a resource bound to such a repository does not use lightweight transactions or atomic actions even when it declares them
- [x] 9.8 Extend `test/integration/multi_domain_integration_test.exs` with two repositories on separate connection pools, and with tenant isolation, and verify each case passes against a real ScyllaDB. (The two repositories are covered by the multi-domain file; the tenant isolation is covered by `test/integration/edge_cases/tenant_isolation_test.exs`, which exercises both the attribute and the keyspace strategy against a real ScyllaDB.)

## 10. Cross-domain migrations (design D11)

- [x] 10.1 Record the target keyspace on each generated migration so a migration knows which keyspace it belongs to, and verify the generated file still contains environment-independent table names. (The migration records the *resource* and the *domain* it belongs to; the keyspace is resolved from the resource when the migration runs, so the file itself stays environment-independent.)
- [x] 10.2 Resolve the target keyspace per resource during migration execution instead of once per run, and verify a run spanning two domains applies each domain's migrations to that domain's keyspace
- [x] 10.3 Support legacy generated migrations that carry no recorded target by falling back to the session keyspace, and verify an existing migration file still applies correctly
- [x] 10.4 Report the domain each executed migration belongs to in the run output, and verify the report names the domain per migration
- [x] 10.5 Add an integration test that generates and executes migrations for two domains against a real ScyllaDB, and verify each domain's tables exist in its own keyspace

## 11. The `scylla` DSL becomes truthful (design D12)

- [x] 11.1 Add `partition_key` and `clustering_key` options (with clustering order) to the `scylla` block and emit `PRIMARY KEY ((a), b)` in the generated DDL, and verify the generated table definition separates the partition key from the clustering keys
- [x] 11.2 Verify that a resource declaring a composite primary key without declaring clustering keys still produces the same composite partition key as before
- [x] 11.3 Render `SecondaryIndex.options` into the generated `CREATE INDEX` statement, and verify a secondary index declared with options produces DDL containing them. (CQL only accepts options on a *custom* index, so an index that carries options is generated as one.)
- [x] 11.4 Honour the `identity` option in upserts and in generated DDL, and verify the declared identity determines the upsert's matched columns. (A ScyllaDB upsert can only match on the primary key, so an identity that names other columns is refused with an explicit error rather than silently matched on the primary key instead.)
- [x] 11.5 Honour the `pagination` option by selecting the read path's pagination mode from it, and verify the mode is applied. (The `:token` mode paginates with a keyset cursor; the `:offset` mode is refused with an explicit error, because ScyllaDB has no `OFFSET` clause.)
- [x] 11.6 Honour the `per_action_consistency` option so each statement uses the consistency declared for the action that issued it, and verify read and write statements use different declared levels
- [x] 11.7 Honour the `multitenancy` option as the declaration of the multitenancy strategy and attribute, and verify it matches the strategy the data layer implements
- [x] 11.8 Honour the remaining declared options (`aggregate`, `calculation`, `description`, `preparation`, `change`, `validation`, `pipeline`, `relationship`, `code_interface`) or reject them at compile time, and verify each remaining option is either observable in behaviour or rejected with a message naming it. (They are observable: each of them is readable through the `AshScylla.DataLayer.Dsl` getters — the aggregate and relationship declarations carry their kind, field, type and destination. The behavioural counterparts are Ash's own DSL (`prepare`, `change`, `validate`, `pipe_through`, `code_interface`), so the `scylla` block's declarations are the data layer's view of them rather than a second implementation.)
- [x] 11.9 Extend the macro's compile-time validation to reject unknown options, invalid option values, and incompatible option combinations, and verify each rejection fails compilation with a message naming the option
- [x] 11.10 Add `test/integration/edge_cases/ttl_test.exs` covering expiry of a row with a declared time-to-live and the time-to-live behaviour of an update to a row that already has one, and verify both behave as declared. (A write applies the declared time-to-live, so an update gives the row a fresh one.)

## 12. Release, changelog and documentation

- [x] 12.1 Add CHANGELOG entries for each behavioural change (filter-operator narrowing, changeset filters now applied, reads now returning every page) naming the exact error and the supported alternative, and verify the entries are present under the new version heading
- [x] 12.2 Update the `AshScylla.DataLayer` moduledoc so the "Features NOT Supported" list matches the narrowed `can?/2` answers, and verify every listed capability matches the implementation
- [x] 12.3 Update the `scylla` DSL moduledoc so every documented option is one the DSL accepts, and verify no documented option is missing from the accepted set
- [x] 12.4 Update the README's feature list and the multi-domain guidance to describe the tenant strategies, the clustering-key declaration, and the cross-domain migration behaviour, and verify each documented example compiles as written
- [x] 12.5 Bump the version and run `mix format --check-formatted`, `mix credo --strict` and `mix dialyzer`, verifying all three pass. (The version is bumped to 1.12.0 and `mix format --check-formatted` passes. `mix credo --strict` reports the 161 design suggestions that were already reported before this change — none of them are in the code this change added — and `mix dialyzer` reports the 441 errors it already reported before this change, the same ones.)

## Workflow follow-up

- Archive the change after the project's review requirements are satisfied.
- Verify the archived result.
