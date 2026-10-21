# Spec Delta

## MODIFIED Requirements

### Requirement: Upserts honour the supplied identity
An upsert SHALL use the identity it is given to determine which columns identify the row. When the data layer supports no identity for the requested upsert, the request SHALL be rejected rather than falling back to an implicit identity.

#### Scenario: Upsert with an explicit identity
- **WHEN** an upsert is issued with an explicit identity
- **THEN** the identity's columns determine the row that is matched and updated

#### Scenario: Upsert without a supported identity
- **WHEN** an upsert is issued and no usable identity is available
- **THEN** the request fails with an explicit error rather than upserting on an implicit identity

#### Scenario: Upsert with an identity over columns other than the primary key
- **WHEN** an upsert is issued with an identity that names columns other than the resource's primary key
- **THEN** the request fails with an explicit error naming the identity and the column sets involved, because a conditional insert can only match on the primary key
