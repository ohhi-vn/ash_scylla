# warning-free-build Specification

## Purpose

Defines the build-quality contract for the library's own source: it compiles without compiler warnings, and the automated build treats a compiler warning as a failure so a warning cannot be introduced unnoticed.

## Requirements

### Requirement: The library's own sources compile without compiler warnings
Compiling the library's own source SHALL produce no compiler warnings. A construct that the compiler can prove is unreachable, or a conditional expression the compiler can prove is always true, SHALL be corrected rather than left in place.

#### Scenario: Compiling the library is warning-free
- **WHEN** the library's sources are compiled
- **THEN** the compiler reports no warnings

#### Scenario: An unreachable clause is introduced
- **WHEN** a clause is added that the compiler can prove can never match
- **THEN** the compiler reports it, and it is removed rather than left in place

#### Scenario: A redundant conditional is introduced
- **WHEN** a conditional expression is added that the compiler can prove is always true or always false
- **THEN** the compiler reports it, and it is corrected rather than left in place

### Requirement: A compiler warning fails the automated build
The automated build SHALL compile the library's own sources with compiler warnings treated as errors, so that a warning introduced by a change fails the build.

#### Scenario: A warning is present in the library's sources
- **WHEN** the automated build compiles the library's sources and the compiler reports a warning
- **THEN** the build fails

#### Scenario: The library's sources are warning-free
- **WHEN** the automated build compiles the library's sources and the compiler reports no warning
- **THEN** the build proceeds

#### Scenario: Warnings outside the library's own sources
- **WHEN** the automated build compiles the library's sources and a warning originates in a dependency or in the test harness rather than in the library's own sources
- **THEN** the build does not fail on that warning
