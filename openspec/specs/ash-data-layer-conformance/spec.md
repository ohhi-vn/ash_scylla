# ash-data-layer-conformance Specification

## Purpose

Defines the contract between the Ash Framework and the ScyllaDB data layer: every capability the data layer advertises to Ash SHALL be genuinely implemented and behave according to Ash semantics, and anything that is not supported SHALL fail loudly instead of silently degrading.

## Requirements

### Requirement: Advertised capabilities are genuinely implemented
The data layer SHALL NOT report a capability as supported unless the corresponding behaviour is fully implemented. When a capability is only partially implemented, the data layer SHALL report it as unsupported so that Ash refuses the request instead of executing it incorrectly.

#### Scenario: Unsupported query shape is refused rather than mis-executed
- **WHEN** an application issues a read whose shape the data layer cannot express in CQL
- **THEN** the data layer reports that shape as unsupported and the request is rejected before any CQL is sent

#### Scenario: Partial support is reported honestly
- **WHEN** a capability is supported for only some relationship types
- **THEN** the data layer reports that capability as unsupported unless every relationship type it applies to is handled

### Requirement: Expression calculations execute without error
A read that includes an expression calculation SHALL execute successfully and SHALL return the calculation's value on every returned record. The data layer SHALL implement Ash's calculation callbacks with the signatures Ash invokes them with.

#### Scenario: Read with an expression calculation
- **WHEN** a read is executed against a resource that declares an expression calculation
- **THEN** the read completes successfully and each returned record carries the calculated value

#### Scenario: Calculation over an empty result set
- **WHEN** a read with an expression calculation matches no records
- **THEN** the read completes successfully and returns an empty list without raising

#### Scenario: Calculation over a partially matching result set
- **WHEN** a read with an expression calculation matches some records
- **THEN** every returned record carries the calculated value and no record is dropped

### Requirement: Changeset filters constrain writes
Updates and destroys SHALL apply the filter attached to the changeset to the generated statement, so that conditions such as optimistic locking and filter-based policies are enforced. When the filter does not match the stored row, the write SHALL fail with a stale-record error and SHALL NOT modify or delete the row.

#### Scenario: Optimistic lock condition is violated
- **WHEN** an update is issued whose changeset filter requires a field value that no longer matches the stored row
- **THEN** the update is rejected with a stale-record error and the stored row is left unchanged

#### Scenario: Optimistic lock condition holds
- **WHEN** an update is issued whose changeset filter matches the stored row
- **THEN** the update is applied

#### Scenario: Destroy with a non-matching filter
- **WHEN** a destroy is issued whose changeset filter does not match the stored row
- **THEN** the destroy is rejected with a stale-record error and the stored row still exists

#### Scenario: Filter on a column that a write cannot filter on
- **WHEN** a changeset filter references a column that is not part of the primary key
- **THEN** the write is rejected with an explicit error explaining that CQL only allows the primary key columns in the WHERE clause of a write, rather than silently ignoring the condition

### Requirement: Distinct queries emit the DISTINCT keyword
A read that requests distinct values SHALL emit a `SELECT DISTINCT` statement so that duplicate rows are removed by the database. The set of distinct columns SHALL be preserved independently of the selected columns of the query. When the requested distinct columns cannot be expressed as a distinct selection in the underlying database, the request SHALL be rejected with an explicit error rather than returning duplicates.

#### Scenario: Distinct read
- **WHEN** a read requests distinct values for columns that support a distinct selection
- **THEN** the generated statement selects distinct rows and returns each distinct combination once

#### Scenario: Distinct read combined with an explicit column selection
- **WHEN** a read requests distinct values and also selects an explicit column list
- **THEN** the distinct columns and the selected columns are both applied and neither overrides the other

#### Scenario: Distinct columns that cannot be expressed distinctly
- **WHEN** a read requests distinct values for columns that the database cannot select distinctly
- **THEN** the request fails with an explicit error naming the columns, and no statement is executed

### Requirement: Unsupported filter operators are rejected
An operator that the data layer cannot translate into CQL SHALL be rejected with an error naming the operator. The data layer SHALL NOT substitute a different operator.

#### Scenario: Unknown operator is rejected
- **WHEN** a filter uses an operator that has no CQL equivalent in the data layer
- **THEN** the request fails with an error that names the unsupported operator and no statement is executed

#### Scenario: Supported operators keep their meaning
- **WHEN** a filter uses an operator that has a CQL equivalent
- **THEN** the generated statement uses that equivalent and not a different comparison

#### Scenario: Multi-value containment across different fields
- **WHEN** a filter combines values from different fields in a disjunction
- **THEN** the request is either expressed as an equivalent supported form or rejected with an explicit error, and is never silently reduced to an equality test

### Requirement: Keyset pagination is honored
Paginated reads that supply a cursor SHALL use that cursor to select the rows that follow or precede it, so that successive pages neither repeat nor skip rows. The default pagination mode SHALL be keyset-based.

#### Scenario: Reading the page after a cursor
- **WHEN** a paginated read is issued with a cursor identifying the last row of the previous page
- **THEN** the returned rows are exactly those that follow that row

#### Scenario: Reading the page before a cursor
- **WHEN** a paginated read is issued with a cursor and a backward direction
- **THEN** the returned rows are exactly those that precede that row

#### Scenario: Cursor beyond the last row
- **WHEN** a paginated read is issued with a cursor that identifies the last row in the table
- **THEN** the read returns an empty page rather than repeating or erroring

### Requirement: Offset requests are not silently ignored
A read that requests an offset SHALL be rejected with an explicit error, because the underlying database has no offset facility. The data layer SHALL NOT accept an offset request and return an unfiltered result.

#### Scenario: Offset request is rejected
- **WHEN** a read requests an offset
- **THEN** the request fails with an explicit error naming the unsupported offset rather than returning an unfiltered result

#### Scenario: Offset of zero
- **WHEN** a read requests an offset of zero
- **THEN** the request succeeds and returns the first page of results

### Requirement: Reads return every matching row
A read SHALL return all rows matching the query, not only those present in the first page of database responses. When the result spans multiple database pages, the read SHALL continue until all pages have been consumed.

#### Scenario: Result larger than one page
- **WHEN** a read matches more rows than fit in a single database page
- **THEN** every matching row is returned and none are omitted

#### Scenario: Result exactly one page
- **WHEN** a read matches exactly the number of rows in a single database page
- **THEN** every matching row is returned

#### Scenario: Empty result
- **WHEN** a read matches no rows
- **THEN** the read returns an empty list

### Requirement: Aggregates compute against concrete fields
Aggregate reads SHALL compute the requested aggregate over the rows matching the query. Sum, average, minimum and maximum aggregates SHALL be evaluated against an explicitly resolved field and SHALL NOT be emitted against the whole row.

#### Scenario: Count aggregate
- **WHEN** an aggregate read requests a count
- **THEN** the count reflects the number of rows matching the query

#### Scenario: Sum aggregate over a field
- **WHEN** an aggregate read requests a sum over a field
- **THEN** the sum reflects that field's values across the matching rows

#### Scenario: Average, minimum and maximum aggregates
- **WHEN** an aggregate read requests an average, minimum or maximum
- **THEN** the result reflects that aggregate over the field's values across the matching rows

#### Scenario: Aggregate with no matching rows
- **WHEN** an aggregate read matches no rows
- **THEN** the read completes successfully and returns the aggregate's documented default value

#### Scenario: Aggregate over grouped rows
- **WHEN** an aggregate read requests grouping
- **THEN** one aggregate result is returned per group, each computed over that group's matching rows

### Requirement: Aggregate results do not require one query per record
An aggregate attached to a read SHALL be computed without issuing a separate query for each returned record when the request shape allows it.

#### Scenario: Aggregate attached to a multi-record read
- **WHEN** a read returns several records and carries an aggregate
- **THEN** the number of statements issued for the read does not grow with the number of records returned

#### Scenario: Aggregate attached to a single-record read
- **WHEN** a read returns one record and carries an aggregate
- **THEN** the aggregate value is present on that record

### Requirement: Bulk creates honour their options
A bulk create SHALL honour the options it is given, including upsert behaviour, upsert keys, upsert conditions, the identity to use, skipped-record reporting, and the tenant to write under. An option that cannot be honoured SHALL be rejected rather than dropped.

#### Scenario: Bulk create with upsert enabled
- **WHEN** a bulk create is requested with upsert enabled
- **THEN** each row is upserted according to the supplied upsert keys and condition rather than inserted unconditionally

#### Scenario: Bulk create with a tenant
- **WHEN** a bulk create is requested under a tenant
- **THEN** each written row carries that tenant, in the same way a single create under that tenant would

#### Scenario: Bulk create reports skipped upserts
- **WHEN** a bulk create with upsert is requested and some rows are skipped by the upsert condition
- **THEN** the result identifies the skipped rows

#### Scenario: Unsupported bulk option is rejected
- **WHEN** a bulk create is requested with an option the data layer cannot honour
- **THEN** the request fails with an explicit error naming that option rather than silently ignoring it

### Requirement: Upserts honour the supplied identity
An upsert SHALL use the identity it is given to determine which columns identify the row. When the data layer supports no identity for the requested upsert, the request SHALL be rejected rather than falling back to an implicit identity.

#### Scenario: Upsert with an explicit identity
- **WHEN** an upsert is issued with an explicit identity
- **THEN** the identity's columns determine the row that is matched and updated

#### Scenario: Upsert without a supported identity
- **WHEN** an upsert is issued and no usable identity is available
- **THEN** the request fails with an explicit error rather than upserting on an implicit identity

#### Scenario: Upsert with an identity over columns other than the primary key
- **WHEN** an upsert is issued with an identity that names columns other than the resource's primary key
- **THEN** the request fails with an explicit error naming the identity and the column sets involved, because a conditional insert can only match on the primary key
