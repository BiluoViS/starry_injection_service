# discovery-file-confidentiality Specification

## Purpose
States the confidentiality guarantee for the endpoint discovery file across its entire write
sequence, including every intermediate state, because the file carries a bearer credential and
a reader only needs one instant in which the bits are loose.

## Requirements

### Requirement: The Credential MUST NOT Be Readable By Another Local User At Any Instant

On a filesystem that enforces ownership permissions, no artifact carrying the apiKey MUST be
readable by group or other at any point in the write sequence. A guarantee that holds only
once the sequence has finished is not a guarantee: a reader polling a predictable path needs
one instant, not the steady state.

#### Scenario: An observer samples the write sequence continuously

- **GIVEN** an observer that repeatedly reads the permission bits of every path involved in
  publishing the discovery file
- **WHEN** the file is written
- **THEN** no sample MUST show group- or other-readable bits on any artifact containing the
  apiKey

#### Scenario: A temporary artifact is created

- **WHEN** an intermediate file is created as part of publishing
- **THEN** it MUST be owner-only from the moment it exists
- **AND** its permissions MUST NOT depend on the process umask

#### Scenario: The published file is inspected after the write

- **WHEN** the write completes
- **THEN** the published file MUST be owner-only

### Requirement: The Credential MUST NOT Become Readable As A Side Effect Of Publishing

Publishing MUST NOT be the step that exposes the credential. The artifact MUST already be
owner-only before it becomes reachable at the published path, so that no ordering of the
sequence can produce a reachable-but-loose state.

#### Scenario: The artifact becomes reachable at its published path

- **GIVEN** an artifact that is about to be published
- **WHEN** it becomes reachable at the path consumers read
- **THEN** it MUST already be owner-only
- **AND** the tightening step MUST NOT be deferred until after it is reachable

#### Scenario: Tightening fails

- **GIVEN** the permission operation cannot be performed
- **WHEN** the write sequence runs
- **THEN** the service MUST NOT be prevented from starting
- **AND** the outcome MUST be observable rather than silent

### Requirement: Coverage MUST Assert The Intermediate State, Not Only The Final One

The regression suite MUST assert the permission bits of intermediate artifacts, not only of
the published file. A test whose name promises the absence of a brief window while asserting
only the end state cannot fail when the window exists, and its name then actively misleads the
next reader.

#### Scenario: The suite runs against a build with the window present

- **GIVEN** an implementation that leaves an intermediate artifact briefly group- or
  world-readable
- **WHEN** the suite runs on a filesystem that enforces ownership permissions
- **THEN** at least one test MUST fail

#### Scenario: A test name promises more than the test asserts

- **GIVEN** a test whose name refers to an interval or an intermediate state
- **WHEN** its assertions are reviewed
- **THEN** they MUST cover what the name claims, or the name MUST be corrected

#### Scenario: The suite runs on a platform without ownership permissions

- **WHEN** the suite runs on a platform where these bits are not meaningful
- **THEN** the permission cases MUST report as skipped
- **AND** they MUST NOT report as passed

### Requirement: An Environment Where The Guarantee Cannot Hold MUST Be Stated

Where the guarantee is documented, any filesystem or mount condition under which it cannot be
enforced MUST be stated alongside it. A guarantee whose exceptions are undocumented is read as
unconditional, and a deployment then places the file somewhere it does not apply.

#### Scenario: The file is placed on a mount that does not honour ownership bits

- **GIVEN** a filesystem whose mount options force permissive modes regardless of what is
  requested
- **WHEN** the discovery file is written there
- **THEN** the documentation MUST state that the guarantee does not hold in that case

#### Scenario: A reader consults the stated guarantee

- **WHEN** the confidentiality guarantee is read
- **THEN** its known exceptions MUST be visible in the same place, not only in an audit record
