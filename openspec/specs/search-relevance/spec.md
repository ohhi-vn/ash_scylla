# search-relevance Specification

## Purpose

Defines the relevance contract: how matched documents are scored and ordered, including field weighting, phrase contributions, and the use of stored document statistics.

## Requirements

### Requirement: Fields can be weighted in scoring
Callers SHALL be able to supply a weight per field. A document's score SHALL reflect per-field term frequencies multiplied by the corresponding field weights. A field without a supplied weight SHALL use weight 1.0, and a field with weight 0 SHALL contribute nothing to the score.

#### Scenario: Title match outranks body-only match
- **WHEN** two documents each contain a query term once, one in the title and one only in the body, and the title field weight is greater than 1
- **THEN** the document with the title match scores higher

#### Scenario: Defaults preserve equal weighting
- **WHEN** no field weights are supplied
- **THEN** scoring is identical to the pre-existing equal-weight sum across fields

#### Scenario: Zero-weighted field is ignored
- **WHEN** a field is supplied with weight 0 and a document contains the query term only in that field
- **THEN** the term contributes nothing to the document's score

### Requirement: Phrase adjacency contributes to score
When a query contains a phrase, documents in which the phrase words occur adjacently in order SHALL score higher than documents containing the same words scattered, holding individual term frequencies equal.

#### Scenario: Adjacent phrase outranks scattered words
- **WHEN** two documents contain the same query terms with equal frequencies, one with the phrase words adjacent and in order and one scattered, under an OR combination that returns both
- **THEN** the document with the adjacent in-order phrase scores higher

### Requirement: Stored statistics drive ranking strategies
TF-IDF and BM25 scoring SHALL use the document statistics maintained at index time (total documents, per-term document frequency, per-document lengths, and average length) without requiring the caller to supply them. Caller-supplied statistics SHALL continue to override stored values.

#### Scenario: BM25 runs without caller-supplied statistics
- **WHEN** a BM25 search runs against an index whose statistics were maintained at index time and no statistics options are passed
- **THEN** results are scored with stored statistics and returned in score order

#### Scenario: Caller-supplied statistics still win
- **WHEN** a caller passes explicit statistics options
- **THEN** those values are used for scoring instead of the stored statistics

### Requirement: Ranking strategies and default are preserved
The `:tf`, `:tfidf`, and `:bm25` strategies SHALL remain available under their existing names, and `:tf` SHALL remain the default when no strategy is specified.

#### Scenario: Default strategy unchanged
- **WHEN** a search specifies no ranking strategy
- **THEN** results are ranked by term frequency as before
