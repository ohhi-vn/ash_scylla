# integration-test-suite Specification

## Purpose

Defines the repository's test contract: the automated build runs the database-backed suite against a real ScyllaDB, a test that cannot reach its database is explicitly reported as skipped instead of silently passing, and the suite covers the edge cases the data layer's behaviour depends on.

## Requirements

### Requirement: Continuous integration runs the database-backed suite
The automated build SHALL provision a ScyllaDB service and run the database-backed test suite against it, so that the behaviour of the library against a real server is verified on every change.

#### Scenario: Continuous integration provisions the database
- **WHEN** the automated build starts
- **THEN** a ScyllaDB service is started and the database-backed suite runs against it

#### Scenario: A database-backed failure fails the build
- **WHEN** a database-backed test fails
- **THEN** the automated build fails

#### Scenario: The database service is torn down
- **WHEN** the database-backed suite completes
- **THEN** the ScyllaDB service is stopped and does not outlive the build

### Requirement: Unreachable-database tests are reported as skipped
A test that requires a database and cannot reach one SHALL be reported as skipped by the test framework, with the reason visible in the test report. It SHALL NOT be reported as passed.

#### Scenario: No database available
- **WHEN** a database-backed test runs and no database can be reached
- **THEN** the test is reported as skipped with a reason naming the unreachable database, and the suite's skipped count reflects it

#### Scenario: A database-backed test that is skipped for another reason
- **WHEN** a database-backed test is skipped for a reason other than an unreachable database
- **THEN** the reported reason names that reason

#### Scenario: The suite fails when a database is required but absent
- **WHEN** the run is configured to require a database and none can be reached
- **THEN** the run fails rather than reporting success

### Requirement: Test tagging states whether a database is required
A test file SHALL be tagged to state whether it needs a database. The default test run SHALL include every test that does not need one, and SHALL exclude every test that does.

#### Scenario: Database-free tests run by default
- **WHEN** the default test run executes
- **THEN** every test that does not require a database is executed

#### Scenario: Database-backed tests are excluded by default
- **WHEN** the default test run executes
- **THEN** every test that requires a database is excluded

#### Scenario: Database-backed tests run when requested
- **WHEN** the database-backed run is requested
- **THEN** every test that requires a database is executed and no database-free test is executed

### Requirement: Placeholder tests do not remain in the suite
A test file whose only content is a skipped assertion that does not exercise any behaviour SHALL be removed rather than left in the suite.

#### Scenario: Placeholder file removed
- **WHEN** the suite is inspected
- **THEN** no test file consists solely of skipped placeholder assertions

### Requirement: Edge cases around empty and null data are covered
The suite SHALL cover reads and writes where the result set is empty, where an attribute is null, and where a collection attribute is empty or contains a null element.

#### Scenario: Read matching nothing
- **WHEN** a read matches no rows
- **THEN** the behaviour is asserted against the database, not only against a stub

#### Scenario: Optional attribute left null
- **WHEN** a record is written with an optional attribute left unset
- **THEN** the stored value is asserted to be null

#### Scenario: Empty collection stored
- **WHEN** a record is written with an empty collection attribute
- **THEN** the stored value is read back and asserted to be an empty collection

#### Scenario: Null inside a collection
- **WHEN** a record is written with a null element inside a collection attribute
- **THEN** the stored value is read back and asserted to preserve the null element

### Requirement: Edge cases around text encoding are covered
The suite SHALL cover writing and reading values containing non-ASCII characters, values containing a single quote, and values whose text could be mistaken for CQL syntax.

#### Scenario: Non-ASCII value round trip
- **WHEN** a record is written with a non-ASCII value
- **THEN** the stored value is read back and asserted to equal the original

#### Scenario: Value containing a quote round trip
- **WHEN** a record is written with a value containing a single quote
- **THEN** the stored value is read back and asserted to equal the original

#### Scenario: Value resembling CQL syntax
- **WHEN** a record is written with a value that resembles a CQL statement
- **THEN** the value is stored as data and the statement it was part of is unaffected

### Requirement: Edge cases around pagination are covered
The suite SHALL cover reading past the last page, reading with a cursor that identifies the last row, and reading an empty table.

#### Scenario: Page beyond the last
- **WHEN** a read requests a page beyond the last available page
- **THEN** an empty page is returned

#### Scenario: Cursor on the last row
- **WHEN** a read is made with a cursor identifying the last row
- **THEN** an empty page is returned and no row is repeated

#### Scenario: Empty table
- **WHEN** a read is made against a table with no rows
- **THEN** an empty list is returned

### Requirement: Edge cases around write failures are covered
The suite SHALL cover a write that omits a required attribute, a write that conflicts with an existing row, and a write the server rejects for any other reason, and SHALL assert that each surfaces as the library's documented error type.

#### Scenario: Duplicate primary key
- **WHEN** a second record with an existing primary key is written
- **THEN** the write is applied as an update of the existing row, because a plain `INSERT` in CQL is an upsert, and the row is not duplicated

#### Scenario: Conflicting write with lightweight transactions
- **WHEN** a write with lightweight transactions conflicts with an existing row
- **THEN** the conflict is reported rather than silently overwriting the row

#### Scenario: Missing required attribute
- **WHEN** a record is written without a required attribute
- **THEN** the write fails with the library's invalid-input error

#### Scenario: Server-side errors surface as library errors
- **WHEN** the database rejects a statement for any reason
- **THEN** the failure is reported as the library's error type rather than as a raw driver error

### Requirement: Edge cases around concurrency and timeouts are covered
The suite SHALL cover concurrent writes against the database, a statement that exceeds the configured timeout, and a database connection that becomes unusable mid-run.

#### Scenario: Concurrent writes
- **WHEN** many writers write at the same time
- **THEN** the run completes without a lost update and without an unhandled failure

#### Scenario: Statement timeout
- **WHEN** a statement exceeds the configured timeout
- **THEN** the failure is reported as a retryable timeout error

#### Scenario: Connection lost mid-run
- **WHEN** the database connection becomes unusable during the run
- **THEN** the failure is reported as a connection error and subsequent requests either reconnect or fail with a connection error

### Requirement: Multi-domain behaviour is covered against a real database
The suite SHALL cover, against a real ScyllaDB, two domains serving same-named resources in different keyspaces, two repositories with separate connection pools, a migration run spanning two domains, and tenant isolation.

#### Scenario: Two domains, same table name
- **WHEN** a row is written through one domain and read through another
- **THEN** the second read does not return that row

#### Scenario: Two repositories
- **WHEN** resources bound to two repositories with different keyspaces are exercised
- **THEN** writes through one are not visible through the other

#### Scenario: Migration run spanning two domains
- **WHEN** migrations for two domains are generated and executed against a real database
- **THEN** each domain's tables exist in its own keyspace

#### Scenario: Tenant isolation
- **WHEN** a row is written under one tenant and read under another
- **THEN** the second read does not return that row

### Requirement: Time-to-live behaviour is covered through the data layer
The suite SHALL cover a resource that declares a time-to-live, including expiry of the row and the effect of updating a row that already has one.

#### Scenario: Row expires
- **WHEN** a resource with a short time-to-live is written to
- **THEN** the row is no longer present after the time-to-live elapses

#### Scenario: Update of a row with a time-to-live
- **WHEN** a row that has a time-to-live is updated
- **THEN** the time-to-live behaviour of the updated row is asserted

### Requirement: Test support modules load exactly once
Starting the test suite SHALL load each repository-owned support module once. A clean test run SHALL NOT emit module-redefinition warnings for support modules loaded through both compilation and test initialization.

#### Scenario: Clean default test startup
- **WHEN** the default unit test command starts from a clean build
- **THEN** test startup completes without redefinition warnings for repository-owned support modules

#### Scenario: Repeated local test invocation
- **WHEN** the unit suite is run more than once in the same checkout
- **THEN** support modules are still loaded once per BEAM invocation and the suite starts normally

### Requirement: Diagnostic probes do not remain as tests
The suite SHALL NOT contain a test whose only behavior prints diagnostic output without asserting behavior. Diagnostic findings SHALL be converted into durable assertions or removed after their investigation is complete.

#### Scenario: Probe converted to a durable test
- **WHEN** a diagnostic probe exposes behavior that matters
- **THEN** the suite contains an assertion-based regression test for that behavior and no print-only probe remains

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
