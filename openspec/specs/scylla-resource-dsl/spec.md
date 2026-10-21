# scylla-resource-dsl Specification

## Purpose

Defines the `scylla` resource declaration block as the single source of truth for a resource's physical table shape and its execution policy, so that every option a resource declares is actually honoured by reads, writes, migrations, and generated DDL.

## Requirements

### Requirement: Every declared DSL option is honoured
Every option accepted by the `scylla` declaration block SHALL affect the behaviour of the resource it is declared on. An option that is accepted but has no effect SHALL NOT be accepted.

#### Scenario: Declared consistency is applied
- **WHEN** a resource declares a consistency level
- **THEN** statements issued against that resource use the declared consistency level

#### Scenario: Declared per-action consistency is applied
- **WHEN** a resource declares consistency levels per action
- **THEN** each statement uses the consistency level declared for the action that issued it

#### Scenario: Declared time-to-live is applied
- **WHEN** a resource declares a time-to-live
- **THEN** writes to that resource apply that time-to-live

#### Scenario: Declared pagination mode is applied
- **WHEN** a resource declares a pagination mode
- **THEN** paginated reads of that resource use the declared mode

#### Scenario: Declared identity is applied
- **WHEN** a resource declares an identity
- **THEN** upserts and migrations for that resource use the declared identity

#### Scenario: Declared multitenancy is applied
- **WHEN** a resource declares a multitenancy strategy and attribute
- **THEN** reads and writes for that resource isolate rows by the declared strategy and attribute

#### Scenario: Declared base filter is applied
- **WHEN** a resource declares a base filter
- **THEN** every read of that resource is constrained by that filter

#### Scenario: Declared description is exposed
- **WHEN** a resource declares a description
- **THEN** that description is available as the resource's description

### Requirement: Partition key and clustering keys are declared separately
A resource SHALL be able to declare which columns form the partition key and which columns form the clustering keys. When a resource declares a composite primary key without distinguishing the two, the data layer SHALL preserve the existing single composite partition key behaviour.

#### Scenario: Partition key and clustering key declared
- **WHEN** a resource declares one partition key column and one or more clustering key columns
- **THEN** the generated table definition declares the partition key separately from the clustering keys

#### Scenario: Clustering order is declared
- **WHEN** a resource declares an ordering for a clustering key
- **THEN** the generated table definition declares that clustering order

#### Scenario: Composite primary key without clustering declaration
- **WHEN** a resource declares a composite primary key and does not declare clustering keys
- **THEN** the generated table definition declares the same composite partition key as before

### Requirement: Secondary index options are reflected in generated DDL
Secondary indexes declared on a resource SHALL be generated with the options the resource declares for them, rather than always as a plain index.

#### Scenario: Secondary index with declared options
- **WHEN** a resource declares a secondary index with options
- **THEN** the generated index statement includes those options

#### Scenario: Secondary index without options
- **WHEN** a resource declares a secondary index with no options
- **THEN** the generated index statement is a plain secondary index on that column

### Requirement: Declared relationship and aggregate metadata is available
Relationship and aggregate declarations on a resource SHALL be retrievable as resource metadata so that tooling and query construction can use them, and the aggregate declarations SHALL state the kind and field of each aggregate.

#### Scenario: Declared aggregate metadata is readable
- **WHEN** a resource declares an aggregate
- **THEN** the aggregate's kind and field can be read from the resource's declaration metadata

#### Scenario: Declared relationship metadata is readable
- **WHEN** a resource declares a relationship
- **THEN** the relationship's type and destination can be read from the resource's declaration metadata

### Requirement: Resource declarations validate at compile time
A `scylla` declaration block containing an unknown option, an invalid value, or an option that cannot apply to the resource SHALL be rejected when the resource is compiled, with a message naming the offending option.

#### Scenario: Unknown option
- **WHEN** a resource's `scylla` block contains an option the block does not define
- **THEN** compilation fails with an error naming that option

#### Scenario: Invalid option value
- **WHEN** a resource's `scylla` block assigns a value outside the option's allowed set
- **THEN** compilation fails with an error naming the option and the allowed values

#### Scenario: Incompatible option combination
- **WHEN** a resource's `scylla` block combines options that cannot apply together
- **THEN** compilation fails with an error explaining the incompatibility

### Requirement: Table and keyspace resolution is explicit and predictable
The table a resource reads from and writes to SHALL be determined by the resource's declarations in a documented order, and the keyspace SHALL be determined by the resource's declaration first and the repository's configuration second.

#### Scenario: Resource declares a table
- **WHEN** a resource declares a table name
- **THEN** statements against that resource target that table

#### Scenario: Resource declares a keyspace
- **WHEN** a resource declares a keyspace
- **THEN** statements against that resource target that keyspace, regardless of the repository's configured keyspace

#### Scenario: Resource declares neither
- **WHEN** a resource declares neither a table nor a keyspace
- **THEN** the table name is derived from the resource's module name and the keyspace comes from the repository's configuration

### Requirement: Repository-level execution switches are honoured
Configuration declared on the repository SHALL affect the resources that use it, including switches that disable lightweight transactions or atomic actions.

#### Scenario: Repository disables lightweight transactions
- **WHEN** a repository is configured to disable lightweight transactions
- **THEN** resources bound to that repository do not use lightweight transactions, even if they declare them

#### Scenario: Repository disables atomic actions
- **WHEN** a repository is configured to disable atomic actions
- **THEN** resources bound to that repository do not use atomic updates or upserts
