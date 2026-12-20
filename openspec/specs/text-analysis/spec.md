# text-analysis Specification

## Purpose

Defines the text-analysis contract: how raw document and query text becomes the terms that are indexed and searched, identically in both directions.

## Requirements

### Requirement: Analysis is identical at index and query time
The same analysis pipeline and options SHALL be applied when indexing a document and when analyzing a query, so a term produced from document text is the term a query produces for the same surface text.

#### Scenario: Morphological variant matches its document form
- **WHEN** a document containing "running" is indexed and a query for "runs" is analyzed with default options
- **THEN** both produce the same term and the document matches

#### Scenario: Option divergence is the caller's explicit choice
- **WHEN** indexing and querying are configured with different analysis options
- **THEN** matching follows the configured divergence rather than a hidden difference

### Requirement: Normalization folds case and diacritics
Normalization SHALL fold letter case and strip diacritic marks, and SHALL treat canonically equivalent Unicode spellings (composed vs decomposed) as the same term.

#### Scenario: Accented and unaccented spellings match
- **WHEN** a document containing "café" is indexed and a query for "cafe" is analyzed
- **THEN** both produce the same term and the document matches

#### Scenario: Composed and decomposed spellings match
- **WHEN** a document contains a composed-accent term and the query uses the decomposed form
- **THEN** both produce the same term and the document matches

### Requirement: Token boundaries handle intra-word punctuation
Tokenization SHALL split on intra-word hyphens and SHALL handle apostrophes consistently, so hyphenated and contracted surface forms index and query to the same tokens. Numeric tokens SHALL be retained as searchable terms.

#### Scenario: Hyphenated compound is searchable by its parts
- **WHEN** a document containing "state-of-the-art" is indexed and the query is "state of the art"
- **THEN** the document matches on the compound's component terms

#### Scenario: Contraction matches its expanded query form
- **WHEN** a document containing "don't" is indexed
- **THEN** a query analyzed from "don't" produces the same tokens and the document matches

#### Scenario: Numbers remain searchable
- **WHEN** a document contains a number such as "2026" and the query is "2026"
- **THEN** the document matches

### Requirement: CJK text is tokenized into searchable units
Tokenization SHALL break runs of CJK characters into overlapping bigram units (with single-character units where a run has length one), so CJK text is searchable without word segmentation.

#### Scenario: CJK substring query matches
- **WHEN** a document contains a multi-character CJK run and the query is a two-character substring of that run
- **THEN** the document matches

#### Scenario: Single CJK character query matches
- **WHEN** a document contains a CJK run and the query is one character from that run
- **THEN** the document matches

### Requirement: Stemming conflates English morphological variants
Stemming SHALL reduce common English inflectional and derivational variants to a shared root following the Porter steps, and SHALL NOT alter terms in scripts the rules do not cover beyond normalization.

#### Scenario: Common variant families share a term
- **WHEN** "running", "runner", and "runs" are analyzed
- **THEN** all three produce the same term

#### Scenario: Non-English term survives stemming
- **WHEN** a non-English term with no applicable Porter suffix is analyzed
- **THEN** the term is unchanged apart from normalization
