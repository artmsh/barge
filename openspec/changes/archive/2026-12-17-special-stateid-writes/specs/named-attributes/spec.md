## ADDED Requirements

### Requirement: Stateids for named-attribute READ and WRITE
READ of a named attribute SHALL take the stateid of an open of it, a lock under one, or the anonymous or bypass stateid. WRITE of a named attribute SHALL take an open of it with write access, or the anonymous or bypass stateid; with those two values the WRITE SHALL follow the WRITE rules for special stateids in access-control and SHALL ask the file's mode. Any other stateid, the one CLOSE leaves included, SHALL answer NFS4ERR_BAD_STATEID.

#### Scenario: Mac writes back an attribute after its CLOSE
- **GIVEN** a Mac mounted with `namedattr` has closed a named attribute it wrote
- **WHEN** it sends the cached value as WRITE with the bypass stateid
- **THEN** the WRITE succeeds

#### Scenario: The stateid CLOSE leaves
- **WHEN** a compound sends CLOSE on a named attribute, then WRITE with the current stateid
- **THEN** the WRITE answers NFS4ERR_BAD_STATEID
