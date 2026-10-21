# Design

## Context

See `proposal.md` — Why for the motivation.

Two compiler warnings, both from Elixir 1.20's new type system (the project declares `elixir: "~> 1.18"` and CI builds on 1.18/1.19, which report neither warning — verified by compiling the project under 1.19.5, where it is warning-free). Elixir 1.20's type inference is what surfaced both, so the warnings are the first evidence of the defects on the versions the project supports.

The facts that shape the approach:

- **The identity shape mismatch.** `Ash.DataLayer.upsert/4` receives the identity Ash resolved for the request. Ash passes `Ash.Resource.Info.identity(resource, name)`, whose value is an `%Ash.Resource.Identity{}` struct. That struct carries the identity's columns in `:keys` (`field_names` holds error-field names, `keys` holds the columns); it has no `:fields` key. `identity_fields/1` matches `%{fields: fields}`, so it returns `nil` for every identity Ash actually produces. Verified empirically: `identity_fields(%Ash.Resource.Identity{keys: [:email]})` returns `nil`.

- **What the primary key means here.** `Ash.Resource.Info.primary_key/1` returns the resource's primary-key attribute names. A conditional insert in CQL (`INSERT ... IF NOT EXISTS`) matches on the primary key only — there is no way to condition an insert on an arbitrary column set. That is why the existing code compares the identity's columns against the primary key and refuses when they differ.

- **Where the identity's columns come from.** Ash computes the upsert keys itself, in `Ash.Actions.Create.commit/1`: `identity |> Map.get(:keys)`, and additionally prepends the multitenancy attribute when the resource uses the `:attribute` strategy. So the set of columns an upsert must match on is the identity's `keys`, plus the tenant column when the resource isolates tenants by attribute.

- **What `do_upsert/5` does with the matched fields.** `do_upsert/5` reads `opts[:fields]` into `matched_fields` and uses it only for a debug log line; the generated statement is built from the row's attributes. The fields do not currently alter the CQL. This matters for the design: the identity's role is to *validate* that the requested match is expressible, not to change the statement.

- **The unreachable clause.** `build_select_clause/5` has eight clauses. The clause at line 256 matches an empty column list with no distinct columns and no aggregates; the clause at line 261 matches a list of columns under the same conditions and then re-tests for the empty list with a `case`. The empty list is therefore consumed by the earlier clause and the `case` arm is unreachable.

- **The CI build.** `mix compile --warnings-as-errors` fails on the library's own warnings but would also fail on warnings from dependencies and from the test harness. In CI, dependencies are compiled first, and `mix test --warnings-as-errors` currently aborts with "redefining module" warnings because `test/support` is compiled both as an `elixirc_paths` entry and again through `Code.require_file/1` in `test/test_helper.exs`.

## Goals / Non-Goals

**Goals:**

- The library's own sources compile without compiler warnings, on every Elixir version the project supports.
- An upsert that names an identity is validated against that identity's real columns, so an identity that cannot be honoured is refused rather than silently ignored.
- A compiler warning in the library's own sources fails the automated build.
- The rendered CQL for every input is unchanged by the cleanup.

**Non-Goals:**

- Changing what an upsert generates. The identity is a validation input, not a statement-shaping input; `do_upsert/5` keeps using the row's attributes to build the statement.
- Changing the multitenancy attribute's role in the primary key. A resource that isolates tenants by attribute declares the tenant column separately; the identity comparison is against the resource's primary key as Ash reports it, which is the set the conditional insert can match on.
- Restructuring `build_select_clause/5` beyond removing the unreachable arm. The clause ordering encodes which query shapes take precedence; only the dead arm is touched.
- Cleaning up the test-support double compilation. The `Code.require_file/1` calls in `test/test_helper.exs` duplicate the `elixirc_paths` entries, which produces redefinition warnings under `mix test --warnings-as-errors`. That is a harness property, not a library defect, and the CI step added by this change is scoped to the library's sources so it does not depend on the harness being cleaned up.

## Decisions

### Read the identity's columns from the shape the framework actually uses

`identity_fields/1` will match `%Ash.Resource.Identity{keys: keys}` instead of `%{fields: fields}`.

*Rationale:* the struct is the only thing `Ash.Resource.Info.identity/2` returns, and the framework's own upsert-key computation reads `Map.get(:keys)`. Matching the struct's `:keys` makes the data layer read the identity the same way Ash does. Matching a plain map on `:keys` was considered and rejected: it accepts shapes the framework never produces, and it would silently treat a malformed identity as one that merely lacks columns.

*Alternative considered:* keep the matcher generic over `%{fields: ...}` and additionally accept `%{keys: ...}`. Rejected — it keeps a branch that can never be reached, which is precisely the defect being repaired.

### Compare the identity's columns against the primary key, and refuse when they differ

The identity branch keeps its existing shape: the identity's columns must match the resource's primary key, otherwise the upsert is refused.

*Rationale:* a conditional insert can only condition on the primary key. An identity over other columns names a uniqueness constraint ScyllaDB cannot express as an upsert, so refusing it is the honest outcome. The existing error message already names the identity and both column sets; it stays.

*Alternative considered:* honour the identity by matching on its columns regardless of the primary key. Rejected — CQL cannot express it, and emitting a statement that conditions on the wrong columns would be the silent mis-execution the conformance spec forbids.

*Alternative considered:* treat the identity as advisory and continue matching on the primary key. Rejected — that is the current behaviour, and the archived spec already requires the request to be rejected rather than falling back to an implicit identity.

### Keep the `nil` identity path delegating to `upsert/3`

An upsert with no identity continues to delegate to `upsert/3` exactly as today.

*Rationale:* Ash calls `upsert/4` with a `nil` identity for every ordinary upsert, including `bulk_create` paths that pass no identity at all. Only a caller that names an identity reaches the validation branch. This keeps the change confined to the identity the caller actually supplied.

### Remove the unreachable `case` arm rather than the clause that shadows it

The clause at line 256 (`[]` columns, no distinct, no aggregates) is retained; the `case` in the clause at line 261 is replaced by the direct expression it reduces to for every reachable input.

*Rationale:* the two clauses together express "an empty column list selects everything" and "a non-empty column list selects those columns". Deleting the `case` arm and letting the earlier clause own the empty list keeps both behaviours and removes the dead branch. The alternative — deleting the earlier clause and letting the `case` own both — was tested and behaves identically, but it leaves the empty-list behaviour inside a `case` in a clause that is otherwise a straightforward mapping, which reads less directly.

### Scope the CI gate to the library's own sources

The CI workflow gains a step that compiles with warnings treated as errors.

*Rationale:* `--warnings-as-errors` fails the build for any warning the compiler raises for the project being compiled. Dependency warnings are a property of the dependencies and are outside this library's control; the test-support redefinition warnings are a property of the harness. The step therefore compiles the `dev` environment (which compiles `lib` only — `elixirc_paths` adds `test/support` only in the `test` environment) and does not extend `--warnings-as-errors` to the test run.

*Alternative considered:* apply `--warnings-as-errors` to the test run as well, and fix the test-support double compilation at the same time. Rejected — it couples this change to a harness cleanup that is not needed for the stated goal, and it widens the blast radius of the change to the whole suite.

*Alternative considered:* gate only on the Elixir versions that report the warnings today. Rejected — the gate is not about the two warnings that exist now; it is about not adding new ones. Elixir 1.20's type system finds a class of defect that 1.18/1.19 do not, so the gate is placed where those warnings are visible, and the existing matrix continues to build the versions the project supports.

### Use the existing error type and raise style

The refusal uses `raise AshScylla.Error` with a message, matching how the data layer refuses offsets, unknown filter operators, and other unsupported shapes.

*Rationale:* an unsupported request shape is a programming error in the caller's configuration, not a runtime condition to be returned as `{:error, _}`. Raising is the established convention in this module, and the surrounding call sites already treat the raised error as the signal.

## Risks / Trade-offs

- **[An application upserts with an identity over a non-primary-key column and now fails where it previously succeeded]** → This is the intended correction: the archived conformance spec already requires the refusal, and the previous behaviour silently matched on the primary key, which is a different row than the caller asked for. The error message names the identity, its columns, and the primary key, so the fix is to declare the identity over the primary key or to use a plain upsert. The CHANGELOG entry records this as a behaviour change.

- **[An application passes a hand-built map as an identity rather than an `Ash.Resource.Identity` struct]** → Such a value is not something the framework produces, and under the new matcher it is treated as "no identity supplied" and the upsert proceeds against the primary key. This matches how the framework's own data layers treat an unrecognised identity, and is preferable to raising on a value the framework would never send.

- **[The CI gate is added on a version whose warnings differ from the versions in the test matrix]** → The gate is a separate step from the existing test matrix, so a warning that appears on one version does not fail the matrix job on another. This is deliberate: the matrix proves the library works on each supported version, and the gate proves the sources are clean where the compiler can see it.

- **[The fix is validated against the Elixir version in use, but the library still supports 1.18 and 1.19]** → Both are verified: the project compiles warning-free under 1.19.5, and the corrected constructs are plain pattern matching that behaves identically on every supported version. The change introduces no syntax newer than what the project already uses.

- **[A dependency later starts emitting a warning that the gate turns into a build failure]** → The gate compiles the project, and dependency compilation is a separate step in the workflow, so a dependency warning does not fail the library's own compile. If that ever changes, the gate is scoped tightly enough to be adjusted in one place.

## Migration Plan

No data migration and no deployment ordering: the change is in the library's source and takes effect with the next release.

Rollback is a source revert. Because the refusal is a behaviour change rather than a data change, an application that depends on the previous silent fallback would begin seeing `AshScylla.Error` on the affected upserts; reverting the library restores the previous behaviour in full.

## Open Questions

None. The choices above settle the approach, the specs, and the task breakdown.
