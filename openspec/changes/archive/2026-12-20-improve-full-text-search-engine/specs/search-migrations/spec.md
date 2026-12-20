# Spec Delta

## ADDED Requirements

### Requirement: Generated migration emits the revised search schema
When search is enabled, codegen SHALL emit `CREATE TABLE IF NOT EXISTS` statements for the full revised search schema — including adjacency (bigram) postings and per-field posting storage — alongside the existing postings and document-statistics tables, using unqualified table names.

#### Scenario: Codegen emits adjacency and per-field tables
- **WHEN** `mix ash.codegen` runs in a search-enabled project with no prior search migration
- **THEN** the generated migration contains creation statements for the adjacency and per-field posting tables in addition to the existing search tables

#### Scenario: Runtime table creation matches generated schema
- **WHEN** `AshScylla.Search.create_tables/2` runs against an empty keyspace
- **THEN** the created tables match the generated migration's schema

### Requirement: Existing tables are never silently altered in place
Neither codegen nor the migrator SHALL alter pre-existing search tables in place to the revised schema. `CREATE TABLE IF NOT EXISTS` against a keyspace holding the previous schema SHALL be a no-op for those tables, and the upgrade path SHALL be dropping and recreating the search tables and reindexing documents, as documented in the usage guide.

#### Scenario: Re-running migration over old schema is a no-op
- **WHEN** the generated search migration executes against a keyspace whose search tables use the previous schema
- **THEN** existing table definitions are unchanged and no statement errors

#### Scenario: Rebuild path is documented
- **WHEN** an operator upgrades an existing deployment
- **THEN** the usage guide describes dropping the search tables, recreating them from the new migration, and reindexing all documents
