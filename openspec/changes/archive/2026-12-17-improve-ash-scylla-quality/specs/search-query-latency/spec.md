# Spec Delta

## ADDED Requirements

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
