# search-query-language Specification

## Purpose

TBD - Update Purpose after archive.

## Requirements

### Requirement: Prefix terms expand to matching vocabulary
A term followed by `*` SHALL match every analyzed term beginning with the analyzed prefix. Expansion SHALL be bounded by an explicit cap; when the vocabulary matching a prefix exceeds the cap, the search SHALL fail with an explicit error rather than silently returning partial results.

#### Scenario: Prefix matches morphological variants
- **WHEN** documents contain "elixir" and "elixirs" and the query is `elix*`
- **THEN** both documents match

#### Scenario: Over-broad prefix fails explicitly
- **WHEN** a prefix matches more vocabulary terms than the expansion cap allows
- **THEN** the search returns an error naming the cap, not a partial result set

### Requirement: Terms and phrases can be scoped to a field
A term or phrase MAY be scoped with a `<field>:` prefix. A scoped term SHALL match only postings from that field. Scoping to a field that was not indexed for a document SHALL NOT match that document. An unknown field name SHALL produce an explicit error.

#### Scenario: Field-scoped term ignores other fields
- **WHEN** "elixir" appears only in a document's body and the query is `title:elixir`
- **THEN** the document does not match

#### Scenario: Field-scoped phrase matches within the field
- **WHEN** a title contains the adjacent words "web framework" and the query is `title:"web framework"`
- **THEN** the document matches

#### Scenario: Unknown field is rejected
- **WHEN** the query scopes a term to a field that does not exist in the indexed fields
- **THEN** the search returns an explicit error

### Requirement: Parenthesized groups control precedence
Parentheses SHALL group sub-expressions so boolean operators apply to the group as a unit. `NOT` and `-` SHALL be able to negate a phrase or a parenthesized group, not only a single term.

#### Scenario: Grouped OR inside AND
- **WHEN** the query is `(elixir OR erlang) AND beam`
- **THEN** documents matching beam and at least one of elixir/erlang match, and documents matching elixir without beam do not

#### Scenario: Negated phrase
- **WHEN** the query is `elixir NOT "web framework"`
- **THEN** documents matching the phrase are excluded even if they contain elixir

#### Scenario: Negated group
- **WHEN** the query is `elixir -(java OR scala)`
- **THEN** documents matching java or scala are excluded

### Requirement: Existing query syntax remains valid
Previously valid queries — space-separated terms (implicit AND), `AND`/`OR`/`NOT`, `-term` exclusion, and quoted phrases — SHALL continue to parse and execute with their established meanings, except that phrase semantics are governed by the adjacency requirements of the search execution capability.

#### Scenario: Legacy query still parses
- **WHEN** the query is `learning phoenix NOT framework`
- **THEN** it parses and executes as an AND of learning and phoenix excluding framework
