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
