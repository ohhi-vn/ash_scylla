# Proposal

## Why

`mix compile --force` reports two warnings in the library's own source, both of which are symptoms of real defects rather than noise:

1. `lib/ash_scylla/data_layer/query_builder.ex:264` — a clause of `build_select_clause/5` can never match, because the preceding clause already covers the empty column list.
2. `lib/ash_scylla/data_layer.ex:1214` — the compiler proves the `identity &&` guard is always true, which happens because `identity_fields/1` matches on `%{fields: ...}` — a shape `Ash.Resource.Identity` never has. The real struct carries its columns in `:keys`. As a result `identity_fields/1` returns `nil` for every real identity, the branch that validates an identity against the primary key is unreachable, and an upsert that names an identity is silently performed against the primary key instead.

The second defect means the library does not do what its own archived specification requires: `ash-data-layer-conformance` states that an upsert "SHALL use the identity it is given to determine which columns identify the row" and that an upsert with no usable identity "SHALL be rejected rather than falling back to an implicit identity".

## What Changes

- **Make an upsert honour the identity it is given.** `identity_fields/1` will read the columns from the shape `Ash.Resource.Identity` actually has (`:keys`), so the identity is recognised instead of discarded. An upsert whose identity names columns other than the primary key is refused with an explicit `AshScylla.Error` naming the identity and both column sets, because a ScyllaDB conditional insert can only match on the primary key. **BREAKING**: such an upsert previously succeeded by silently matching on the primary key; it now fails loudly.
- **Remove the unreachable clause** in `build_select_clause/5`. The empty column list is already handled by the preceding clause, so the `case` arm that re-handles it is deleted and the remaining clause states the non-empty case directly. The rendered statement for every input is unchanged.
- **Stop the compiler from being told a falsehood.** The `identity &&` guard is dropped because the identity is now known to be present on that path.
- **Make a compiler warning fail the build.** The CI workflow gains a step that compiles with warnings treated as errors, so a warning introduced later is caught by the build instead of being noticed later. The step is scoped to the library's own `lib/` sources: the test-support files are compiled twice by the suite (once as `elixirc_paths` and once through `Code.require_file/1` in `test/test_helper.exs`), which produces module-redefinition warnings that are a property of the harness rather than of the library.

## Capabilities

### New Capabilities

- `warning-free-build`: The library's own sources compile without compiler warnings, and the automated build treats a compiler warning as a failure.

### Modified Capabilities

- `ash-data-layer-conformance`: The "Upserts honour the supplied identity" requirement is restated to say what happens when an identity is supplied and cannot be honoured — the request is refused with an explicit error naming the identity, rather than being performed against an implicit identity.

## Impact

- **Code:** `lib/ash_scylla/data_layer.ex` (the `identity_fields/1` matcher and the `upsert/4` identity branch), `lib/ash_scylla/data_layer/query_builder.ex` (the unreachable clause of `build_select_clause/5`).
- **Behaviour:** an upsert issued with an identity over columns other than the primary key now raises `AshScylla.Error` instead of quietly matching on the primary key. An upsert with no identity, and an upsert whose identity is over the primary key, behave as before.
- **CI:** `.github/workflows/ci.yml` gains a warnings-as-errors compile step.
- **Tests:** a regression test covers the identity paths that were previously unreachable, and the existing upsert tests continue to pass unchanged.
- **API and dependencies:** no public API changes; no dependency changes.
