## ADDED Requirements

### Requirement: Attribute names
READDIR SHALL list, and OPEN and LOOKUP SHALL find, attributes with names of any length the server's system allows (250 bytes on the Linux build, 127 on the macOS build). Filehandles of attributes SHALL stay valid across restarts and upgrades. A name with a NUL byte SHALL be refused by every operation. RENAME of an attribute to its own name SHALL answer OK and change nothing.

#### Scenario: 250-byte name
- **GIVEN** a `user.` xattr set on the NAS with a name of 250 bytes
- **WHEN** a client lists the file's attributes, then opens and reads that one
- **THEN** it is listed once and its value arrives

#### Scenario: NUL in a name
- **WHEN** a client REMOVEs the attribute `b\0c` of a file that has an attribute `b`
- **THEN** barge answers an error and `b` is still there

### Requirement: Stable attribute cookies
A READDIR cookie of an attribute directory SHALL stay valid while attributes are added and removed: a listing SHALL return each attribute that is there throughout once.

#### Scenario: Remove while listing
- **WHEN** a client lists 60 attributes in small pages and removes those of each page before it asks for the next
- **THEN** all 60 are listed

## MODIFIED Requirements

### Requirement: Stateids for named-attribute READ and WRITE
READ of a named attribute SHALL take the stateid of an open of it, a lock under one, or the anonymous or bypass stateid. WRITE and SETATTR of size SHALL take an open of it with write access, or the anonymous or bypass stateid; those two SHALL follow the rules for special stateids in access-control and SHALL ask the file's mode. Any other stateid, the one CLOSE leaves included, SHALL answer NFS4ERR_BAD_STATEID.

#### Scenario: Mac writes back an attribute after its CLOSE
- **GIVEN** a Mac mounted with `namedattr` has closed a named attribute it wrote
- **WHEN** it sends the cached value as WRITE with the bypass stateid
- **THEN** the WRITE succeeds

#### Scenario: The stateid CLOSE leaves
- **WHEN** a compound sends CLOSE on a named attribute, then WRITE with the current stateid
- **THEN** the WRITE answers NFS4ERR_BAD_STATEID

#### Scenario: Size with a read-only open
- **WHEN** a client sets a named attribute's size with the stateid of an open of it that has read access only
- **THEN** barge answers NFS4ERR_OPENMODE and the value is unchanged
