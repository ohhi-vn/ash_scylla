# search-query-latency Specification

## Purpose

Defines how posting-list fetches execute during search so that query latency stays proportional to the documents that actually match, not to the size of every posting list consulted.

## Requirements

### Requirement: Posting fetches use prepared statements
The posting-list fetch statements SHALL be executed as prepared statements so the server does not re-parse CQL on every fetch. If the connection or repo does not support preparation, the system SHALL fall back to simple query execution and still return correct results.

#### Scenario: Repeated fetches reuse a prepared statement
- **WHEN** the same posting-fetch statement is executed for a second term in the same keyspace with the same shard configuration
- **THEN** the statement is prepared once and re-executed with bound parameters, without resending the CQL text for parsing

#### Scenario: Preparation unsupported
- **WHEN** the underlying repo does not expose statement preparation
- **THEN** posting fetches still succeed via simple query execution

### Requirement: Shard fan-out fetch strategy
Search SHALL support a fetch strategy that issues one single-partition posting query per shard concurrently, so that pages of a hot term drain in parallel instead of sequentially. The default strategy SHALL remain the single multi-partition `shard IN (...)` query. The choice of strategy SHALL be observable behavior of no concern to callers: both MUST return identical result sets for identical data.

#### Scenario: Hot term with fan-out enabled
- **WHEN** a posting fetch executes with the fan-out strategy against a term whose posting list spans multiple pages
- **THEN** each shard's pages drain concurrently and the union of all shards equals the multi-partition strategy's result

#### Scenario: Strategy equivalence
- **WHEN** the same query runs with the fan-out strategy and with the default multi-partition strategy against the same index
- **THEN** both return the same set of matching document IDs with the same per-term frequencies

### Requirement: Document statistics maintained at index time
Indexing, updating, and deleting a document SHALL keep document statistics consistent: the number of indexed documents, each term's document frequency, and each document's length (total term frequency). Search SHALL use these statistics to order terms by selectivity and to compute corpus-based ranking scores (TF-IDF/BM25) without requiring callers to supply them.

#### Scenario: Statistics reflect indexing
- **WHEN** a new document is indexed with terms A, B, C
- **THEN** the document count increases by one, each term's document frequency increases by one, and the document's length equals the total term frequency across fields

#### Scenario: Statistics reflect deletion
- **WHEN** an indexed document is deleted from the index
- **THEN** the document count decreases by one, the affected terms' document frequencies decrease accordingly, and the document's length entry is removed

### Requirement: Rarest-first candidate intersection
For a multi-term AND group with known document frequencies, the system SHALL fetch the rarest term's full posting list first and fetch the remaining terms restricted to the candidate document IDs from prior intersections. When document frequencies are missing or stale for a term, the system SHALL fall back to fetching that term's full posting list and MUST still return the same results as unrestricted fetching.

#### Scenario: Mixed rare and hot terms
- **WHEN** a query contains a rare term and a hot term, and statistics show the rare term has the lower document frequency
- **THEN** the rare term's posting list is fetched first and the hot term is fetched only for the candidate IDs, so the amount of fetched data is proportional to the rare term's posting list rather than the hot term's

#### Scenario: Missing statistics degrade gracefully
- **WHEN** a term has no recorded document frequency (e.g. the stats table was created after indexing began)
- **THEN** the term is fetched with its full posting list and the query results remain complete and correct

### Requirement: Ranking behavior unchanged
The fetch strategies and statistics MAY make ranking inputs more accurate, but the ranking semantics (TF, TF-IDF, BM25 with caller-supplied statistics taking precedence over derived ones) SHALL remain unchanged. Caller-supplied statistics options MUST continue to override internally derived ones.

#### Scenario: Caller-supplied stats still win
- **WHEN** a caller passes explicit `doc_freqs` or `total_docs` options to a search
- **THEN** the supplied values are used for scoring instead of the stored statistics

### Requirement: Bounded concurrent posting fetches remain complete
Posting fetches that run concurrently SHALL bound the number of simultaneously issued database queries while still following every page needed to produce the complete result. Concurrency limits SHALL NOT drop, truncate, or reorder posting rows in a way that changes the result set.

#### Scenario: Many concurrent shard fetches stay bounded and complete
- **WHEN** a fan-out search fetches postings for many shards
- **THEN** no more than the configured fetch concurrency is active at once and the returned postings equal the multi-partition result for the same data

#### Scenario: Many concurrent term fetches stay bounded and complete
- **WHEN** a search group fetches postings for many positive terms concurrently
- **THEN** every term's posting pages are consumed and the intersection or union matches the sequential result

### Requirement: Candidate-restricted fetches cover every candidate chunk
Rarest-first candidate intersection SHALL query every candidate chunk and every returned page until no candidate or page remains. A candidate-restricted failure SHALL fall back to the unrestricted fetch for that term rather than silently producing a partial intersection.

#### Scenario: Candidate set spans multiple chunks
- **WHEN** the rarest term produces more candidate IDs than fit in one candidate chunk
- **THEN** all chunks are fetched and the final intersection contains only documents present in every required term

#### Scenario: Candidate-restricted fetch is rejected
- **WHEN** the database rejects a candidate-restricted posting query
- **THEN** the term is fetched without the candidate restriction and the search result remains complete

### Requirement: Prepared posting fetches follow all pages
When a posting fetch uses a prepared statement, execution SHALL follow paging state until the database reports no further page. Prepared execution SHALL return the same rows as the fallback path for identical data.

#### Scenario: Prepared posting list spans multiple pages
- **WHEN** a prepared posting query returns a paging state
- **THEN** continuation pages are requested with the same prepared statement until the posting list is exhausted

#### Scenario: Prepared page continuation fails
- **WHEN** a prepared posting query fails on a continuation page
- **THEN** the search returns that error instead of a partial posting list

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
