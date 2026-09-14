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
