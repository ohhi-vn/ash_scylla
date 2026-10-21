# multi-domain-support Specification

## Purpose

Defines how an application that hosts several Ash domains, several repositories, and several tenants is served correctly, so that resources in different domains are isolated from one another and every domain's schema and data can be migrated independently and together.

## Requirements

### Requirement: Resources are bound to their domain
A resource's domain SHALL be part of its identity when statements are prepared for it. Two resources in different domains that declare the same table name SHALL remain independently addressable, and each resource SHALL be bound to the repository it declares or to the repository that owns its domain.

#### Scenario: Same resource name in two domains
- **WHEN** two domains each contain a resource with the same name that declares the same table
- **THEN** statements issued through each domain target that domain's own table and the two do not interfere

#### Scenario: Resource bound to an explicit repository
- **WHEN** a resource declares a repository
- **THEN** all statements for that resource are issued through that repository

#### Scenario: Resource bound to its domain's repository
- **WHEN** a resource declares no repository and its domain has one
- **THEN** all statements for that resource are issued through that domain's repository

#### Scenario: Resource bound to no repository
- **WHEN** a resource declares no repository and its domain has none
- **THEN** the request fails with an explicit error naming the resource and stating that no repository is configured

### Requirement: Domains are isolated by keyspace
Statements issued for a resource SHALL target the keyspace that resource's domain declares, or the keyspace of the repository that serves that domain. Data written through one domain SHALL NOT be readable through another domain.

#### Scenario: Domain declares its own keyspace
- **WHEN** a domain's resources declare a keyspace
- **THEN** statements for those resources target that keyspace

#### Scenario: Domain inherits the repository's keyspace
- **WHEN** a domain's resources declare no keyspace
- **THEN** statements for those resources target the keyspace configured on the repository that serves the domain

#### Scenario: Cross-domain reads are isolated
- **WHEN** a row is written through one domain and read through another domain that resolves to a different keyspace
- **THEN** the second read does not return that row

### Requirement: Multiple repositories are supported independently
An application SHALL be able to run several repositories with different node lists, keyspaces, and connection pools at the same time, and each resource's statements SHALL be issued through the repository that serves it.

#### Scenario: Two repositories with different keyspaces
- **WHEN** two repositories are configured with different keyspaces and each serves resources in a different domain
- **THEN** writes through one repository are not visible through the other

#### Scenario: Concurrent use of two repositories
- **WHEN** resources bound to two different repositories are used concurrently
- **THEN** each resource's statements are issued through its own repository and neither is affected by the other's failures

### Requirement: Tenants isolate rows
When a resource declares a multitenancy strategy, reads and writes SHALL be constrained to the rows belonging to the tenant the request is made under, and a request made under one tenant SHALL NOT return or modify another tenant's rows.

#### Scenario: Tenant-scoped read
- **WHEN** a read is made under a tenant
- **THEN** only the rows belonging to that tenant are returned

#### Scenario: Tenant-scoped write
- **WHEN** a write is made under a tenant
- **THEN** the written row is recorded as belonging to that tenant

#### Scenario: Cross-tenant read is empty
- **WHEN** a row is written under one tenant and read under another
- **THEN** the second read does not return that row

#### Scenario: Tenant strategy selects a keyspace
- **WHEN** a resource declares that tenants are separated by keyspace
- **THEN** statements for that resource target the keyspace belonging to the request's tenant

#### Scenario: Bulk write under a tenant
- **WHEN** a bulk write is made under a tenant
- **THEN** every written row belongs to that tenant

### Requirement: Migrations can be generated for several domains at once
The migration tooling SHALL generate migrations for the resources of more than one domain in a single run, and SHALL keep the generated schema for each domain separate so that a change in one domain does not alter another's generated output.

#### Scenario: Generating for two domains
- **WHEN** migration generation runs for an application with two domains
- **THEN** migrations are produced covering the resources of both domains

#### Scenario: Domains do not overwrite each other's generated schema
- **WHEN** migration generation runs twice for an application with two domains
- **THEN** the second run detects the first domain's schema as unchanged and does not regenerate it, and the same for the second domain

#### Scenario: Same table name in two domains
- **WHEN** two domains contain resources that declare the same table name with different columns
- **THEN** the generated migrations for the two domains are kept separate and each reflects its own domain's columns

#### Scenario: A change in one domain does not affect the other
- **WHEN** a resource in one domain gains a column and migrations are regenerated
- **THEN** only that domain's migration output changes

### Requirement: Migrations can be executed across domains
The migration execution tooling SHALL be able to apply the pending migrations of several domains in one run, each against the keyspace that its domain resolves to.

#### Scenario: Executing across two domains
- **WHEN** migration execution runs for an application with two domains that resolve to different keyspaces
- **THEN** each domain's statements are executed against that domain's keyspace

#### Scenario: Execution is reported per domain
- **WHEN** migration execution runs across several domains
- **THEN** the output identifies which domain each executed migration belongs to

#### Scenario: Failure in one domain does not report success for another
- **WHEN** a migration in one domain fails to execute
- **THEN** the run reports the failure and does not report the other domain's migrations as successfully applied

### Requirement: Domain discovery covers the whole application
The tooling SHALL discover every domain declared by the application, including domains declared in different applications of an umbrella, and SHALL allow the caller to select a subset of domains explicitly.

#### Scenario: All domains are discovered
- **WHEN** the tooling enumerates an application's domains
- **THEN** every declared domain is returned, across all applications of an umbrella

#### Scenario: A subset of domains is selected
- **WHEN** the caller selects specific domains
- **THEN** only those domains' resources are processed

#### Scenario: An explicitly named domain that does not exist
- **WHEN** the caller names a domain that is not declared
- **THEN** the tooling fails with an explicit error naming that domain

### Requirement: Domain-aware resources are addressable by name
The tooling SHALL be able to resolve a resource by its fully qualified name including its domain, so that two resources with the same short name in different domains are distinguishable.

#### Scenario: Fully qualified resource lookup
- **WHEN** a resource is looked up by its domain-qualified name
- **THEN** exactly that resource is returned

#### Scenario: Ambiguous short name
- **WHEN** a resource is looked up by a short name that exists in more than one domain
- **THEN** the lookup fails with an explicit error naming the ambiguous short name and the domains that contain it
