# Tasks

## 1. Read the identity's real columns

- [x] 1.1 Change `identity_fields/1` in `lib/ash_scylla/data_layer.ex` to match `%Ash.Resource.Identity{keys: keys}` instead of `%{fields: fields}`, keeping the clause that returns `nil` for anything else, and update its `@spec` to name the identity type. Verify by compiling the file and confirming `identity_fields/1` now returns the identity's columns for a real `%Ash.Resource.Identity{keys: [:email]}` and still returns `nil` for `nil` and for an unrecognised value.

- [x] 1.2 Remove the redundant `identity &&` guard in the error message of `upsert/4` in `lib/ash_scylla/data_layer.ex`, since the identity is present on that path. Verify by compiling and confirming the compiler no longer reports a "conditional expression will always evaluate to" warning at that line.

## 2. Remove the unreachable select-clause arm

- [x] 2.1 In `build_select_clause/5` in `lib/ash_scylla/data_layer/query_builder.ex`, remove the `case` in the clause that matches a list of columns, keeping the clause that matches an empty column list. Verify by compiling and confirming the compiler no longer reports a "clause will never match" warning for that function.

- [x] 2.2 Verify the rendered statement is unchanged for every input shape the clause handles — an empty column list, a non-empty column list, no columns at all, a distinct selection, and a selection combined with aggregates — by asserting the generated CQL for each case is the same before and after the edit. Verify by running the query-builder unit tests and confirming they pass.

## 3. Cover the identity paths that were unreachable

- [x] 3.1 Add unit tests for `AshScylla.DataLayer.upsert/4` covering: an identity over the primary key is accepted and the upsert proceeds; an identity over columns other than the primary key is refused with an error naming the identity and both column sets; and an upsert with no identity still delegates to the plain upsert path. Verify by running the new tests and confirming each passes.

- [x] 3.2 Confirm the existing upsert tests still pass unchanged, including the ones that pass a non-identity value in the identity position, and verify by running `mix test test/unit/data_layer/` and confirming the suite is green.

## 4. Gate the build on compiler warnings

- [x] 4.1 Add a step to `.github/workflows/ci.yml` that compiles the library's own sources with warnings treated as errors, in the `dev` environment so that the library's `lib` sources are compiled without the test-support files. Verify by running the same command locally and confirming it succeeds now that the two warnings are fixed.

- [x] 4.2 Confirm the gate does not fail on warnings that originate outside the library's own sources — dependency warnings and the test-support redefinition warnings — by running the step's command in an environment where a dependency emits a warning and confirming the step still passes.

## 5. Record the behaviour change

- [x] 5.1 Add a CHANGELOG entry under the current version heading recording that an upsert naming an identity is now validated against that identity's columns, and that an identity over columns other than the primary key is refused with an explicit error instead of being matched on the primary key. Verify by checking the entry names the exact error and the supported alternative.

- [x] 5.2 Verify the whole library still compiles warning-free and the suite is green, by running `mix compile --force --warnings-as-errors` and `mix test --exclude integration`, and confirming both succeed.

## Workflow follow-up

- Archive the change after the project's review requirements are satisfied.
- Verify the archived result.
