# Spec Delta

## MODIFIED Requirements

### Requirement: Coverage measures library behavior
Coverage reporting SHALL measure the library's own modules and SHALL exclude test-only fixtures that exist only to exercise library behavior. Two gates SHALL apply: the unit run SHALL be gated at the level it reaches without a database, and the combined unit and integration run SHALL be gated at 95%. Both gates SHALL run in continuous integration so that coverage cannot regress unnoticed.

#### Scenario: Coverage gate run
- **WHEN** coverage runs with the unit suite
- **THEN** test-support fixture modules do not dilute the result and the reported library coverage meets the unit gate

#### Scenario: Production gap remains visible
- **WHEN** a production module lacks behavioral coverage
- **THEN** the coverage report identifies that production gap rather than masking it with fixture-module exclusions

#### Scenario: Coverage below the gate fails the build
- **WHEN** a coverage run reports less than its gate
- **THEN** the run exits non-zero and the build fails

## ADDED Requirements

### Requirement: Combined coverage is verified against a real database
The combined unit and integration coverage SHALL be measured against a real ScyllaDB and SHALL be at least as high as the unit gate. When no database is available, the verification SHALL be recorded as not performed rather than assumed to pass.

#### Scenario: Combined run meets the gate
- **WHEN** the full suite runs with coverage against a real ScyllaDB
- **THEN** the reported total coverage is at least 95%

#### Scenario: Database-only behavior is covered by integration tests
- **WHEN** a production branch can only execute against a real database
- **THEN** the integration suite covers it and the combined report shows it covered

#### Scenario: Combined verification unavailable
- **WHEN** no ScyllaDB is reachable for the combined run
- **THEN** the result is recorded as not verified with the reason, not reported as passing

### Requirement: Fixed defects have regression tests
Each defect that has been fixed in the library SHALL be pinned by at least one test that fails if the fix is reverted.

#### Scenario: Reintroduced defect is caught
- **WHEN** a previously fixed defect is reintroduced
- **THEN** at least one test fails

#### Scenario: Regression test describes the fixed behavior
- **WHEN** a regression test is inspected
- **THEN** its name and assertion describe the fixed behavior rather than the internal implementation

### Requirement: Heavy scenarios are exercised
The suite SHALL exercise behavior at scale: many concurrent operations, results spanning several server pages, large batches, deeply nested filters, large payloads, and bounded search fan-out.

#### Scenario: Concurrent operations at volume
- **WHEN** many read and write operations run concurrently
- **THEN** every operation completes with a correct result and no unhandled failure

#### Scenario: Result spanning many pages
- **WHEN** a read returns more rows than fit in several server pages
- **THEN** every row is returned exactly once

#### Scenario: Large batch
- **WHEN** a batch or bulk create contains a large number of statements
- **THEN** every statement is executed and chunking boundaries neither lose nor duplicate rows

#### Scenario: Deeply nested filter
- **WHEN** a filter nests boolean and comparison expressions deeply
- **THEN** it is translated correctly or rejected with an explicit error, and never silently reduced to a weaker filter

#### Scenario: Large payload
- **WHEN** a value close to the configured size limit is written and read back
- **THEN** the value round-trips unchanged

#### Scenario: Search fan-out stays bounded
- **WHEN** a search matches many documents
- **THEN** the number of concurrent fetches stays bounded and every matching document is considered

### Requirement: Tests assert observable behavior
Every test in the suite SHALL assert observable behavior. A test that only prints diagnostics, duplicates another test without added assertions, or cannot fail SHALL be removed or strengthened.

#### Scenario: Weak test removed or strengthened
- **WHEN** a test asserts nothing that can fail
- **THEN** it is replaced by an assertion that can fail or removed from the suite

#### Scenario: Duplicated scenario consolidated
- **WHEN** two tests exercise the same behavior with no additional assertion
- **THEN** one is removed or the pair is consolidated into a stronger test

#### Scenario: Skip states its reason
- **WHEN** a test is skipped
- **THEN** the reported reason names why it cannot run
