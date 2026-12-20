# search-migrations Specification

## Purpose

Wires the search engine's inverted-index schema into the standard Ash codegen/migration lifecycle so that a keyspace bootstrapped with `mix ash.codegen` + `mix ash.migrate` gets the search tables without any manual DDL step.

## Requirements

### Requirement: Search schema opt-in via repo config
The search engine schema SHALL be included in migration generation only when the repo is configured with `search_enabled: true`. When the flag is absent or `false`, codegen SHALL produce no search-table DDL and migrate SHALL NOT touch search tables.

#### Scenario: Repo with search enabled
- **WHEN** `mix ash.codegen` runs in a project whose repo config sets `search_enabled: true` and no search migration has been generated before
- **THEN** a migration file containing `CREATE TABLE IF NOT EXISTS` statements for the search tables (including the document-statistics table) is generated alongside the resource migrations

#### Scenario: Repo without the flag
- **WHEN** `mix ash.codegen` runs in a project whose repo config does not set `search_enabled: true`
- **THEN** no search-table DDL is emitted and no search snapshot marker is created

### Requirement: Search migration is idempotent and emitted once
The generated search migration SHALL use `CREATE TABLE IF NOT EXISTS` statements so re-running it against a keyspace that already has the tables (e.g. created via `AshScylla.Search.create_tables/2`) is a no-op. After the search migration has been generated, subsequent codegen runs SHALL NOT emit it again until its snapshot marker is removed or invalidated.

#### Scenario: Repeat codegen does not duplicate
- **WHEN** `mix ash.codegen` runs a second time with `search_enabled: true` and no changes since the first run
- **THEN** no additional search migration file is created

#### Scenario: Tables already exist on the server
- **WHEN** `mix ash.migrate` executes the search migration against a keyspace where the search tables already exist
- **THEN** all statements succeed without altering existing table definitions

### Requirement: Search tables follow the standard migration lifecycle
The search migration SHALL be executed by `mix ash.migrate` exactly like resource migrations: loaded from the same migrations directory, executed via the same migrator, and included in `--dry-run` reporting.

#### Scenario: Dry run reports search statements
- **WHEN** `mix ash.migrate --dry-run` runs with a generated search migration present
- **THEN** the search migration file is reported among the migrations to execute

### Requirement: Migration files use unqualified table names
Generated search-table DDL SHALL use table names without a keyspace prefix, relying on the migrator session's keyspace so the same migration file works for any environment keyspace.

#### Scenario: Same migration for dev and prod keyspace
- **WHEN** the search migration is executed against a session whose keyspace is `my_app_dev` and then against one whose keyspace is `my_app`
- **THEN** the tables are created inside each session's keyspace without modifying the migration file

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
