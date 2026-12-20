# Spec Delta

## ADDED Requirements

### Requirement: Phrase fetches are adjacency-complete
A phrase fetch SHALL return only documents in which the phrase's analyzed words occur adjacently and in order within a single field, following every page of every required posting fetch. Phrase fetches SHALL run through the same bounded-concurrency machinery as other posting fetches and SHALL NOT silently degrade to unordered matching when adjacency data is required.

#### Scenario: Adjacent in-order words match
- **WHEN** a document's title contains "phoenix framework" adjacently and the query phrase is `"phoenix framework"`
- **THEN** the document matches the phrase

#### Scenario: Same words, wrong order or scattered, do not match
- **WHEN** a document contains "framework" before "phoenix", or contains both words far apart
- **THEN** the document does not match the phrase

#### Scenario: Phrase postings span multiple pages
- **WHEN** a phrase's posting fetch returns continuation pages
- **THEN** all pages are consumed and the result contains every document with the adjacent phrase

### Requirement: Prefix expansion fetches are bounded and complete
Expanding a prefix term SHALL fetch the postings of every vocabulary term within the expansion cap, through the bounded-concurrency machinery, following all pages. The combined result SHALL equal the union of the expanded terms' results. Exceeding the cap SHALL surface the explicit error defined by the query-language capability instead of a partial fetch.

#### Scenario: Prefix spans multiple expanded terms
- **WHEN** documents contain variants matched by `elix*` across several shards and pages
- **THEN** the result equals the union of posting results for every expanded term, with no page dropped

#### Scenario: Expansion respects the concurrency bound
- **WHEN** a prefix expands to many terms fetched concurrently
- **THEN** no more than the configured fetch concurrency is active at once

### Requirement: Field-scoped fetches read only the scoped field's postings
A field-scoped term or phrase fetch SHALL consult only that field's postings and SHALL return the same result set as filtering the unscoped fetch to documents containing the term in that field.

#### Scenario: Scoped fetch equals filtered unscoped fetch
- **WHEN** the same term is fetched scoped to a field and unscoped-then-filtered over identical data
- **THEN** both result sets are equal
