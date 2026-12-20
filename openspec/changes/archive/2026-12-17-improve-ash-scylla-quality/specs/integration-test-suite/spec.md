# Spec Delta

## ADDED Requirements

### Requirement: Test support modules load exactly once
Starting the test suite SHALL load each repository-owned support module once. A clean test run SHALL NOT emit module-redefinition warnings for support modules loaded through both compilation and test initialization.

#### Scenario: Clean default test startup
- **WHEN** the default unit test command starts from a clean build
- **THEN** test startup completes without redefinition warnings for repository-owned support modules

#### Scenario: Repeated local test invocation
- **WHEN** the unit suite is run more than once in the same checkout
- **THEN** support modules are still loaded once per BEAM invocation and the suite starts normally

### Requirement: Diagnostic probes do not remain as tests
The suite SHALL NOT contain a test whose only behavior prints diagnostic output without asserting behavior. Diagnostic findings SHALL be converted into durable assertions or removed after their investigation is complete.

#### Scenario: Probe converted to a durable test
- **WHEN** a diagnostic probe exposes behavior that matters
- **THEN** the suite contains an assertion-based regression test for that behavior and no print-only probe remains

### Requirement: Coverage measures library behavior
Coverage reporting SHALL measure the library's own modules and SHALL exclude test-only fixtures that exist only to exercise library behavior. The configured 85% coverage gate SHALL be evaluated against that library coverage and SHALL pass only when behavioral tests exercise enough production code.

#### Scenario: Coverage gate run
- **WHEN** coverage runs with the unit suite
- **THEN** test-support fixture modules do not dilute the result and the reported library coverage meets the configured threshold

#### Scenario: Production gap remains visible
- **WHEN** a production module lacks behavioral coverage
- **THEN** the coverage report identifies that production gap rather than masking it with fixture-module exclusions
