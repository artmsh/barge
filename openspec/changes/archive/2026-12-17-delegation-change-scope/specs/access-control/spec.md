## MODIFIED Requirements

### Requirement: Special stateids
READ, READ_PLUS, SEEK, the COPY and CLONE sources, WRITE, SETATTR of size and a named attribute's WRITE SHALL accept the anonymous and the bypass stateid (RFC 8881 §8.2.3), with the file's mode deciding. A conflicting deny open SHALL refuse them (NFS4ERR_SHARE_DENIED), as SHALL a grace period started with `barge.deny` present (NFS4ERR_GRACE); a read with the bypass one passes both. A write with any other stateid that is no open's or lock's SHALL get NFS4ERR_BAD_STATEID.

#### Scenario: Anonymous read against deny-read
- **WHEN** a file is open with deny READ and another client READs it with the anonymous stateid
- **THEN** barge answers NFS4ERR_SHARE_DENIED

#### Scenario: Bypass stateid
- **WHEN** the same READ uses the all-ones bypass stateid
- **THEN** it succeeds

#### Scenario: macOS writes back after its last CLOSE
- **GIVEN** a Mac opened a file, wrote it and closed it, and still holds cached data for it
- **WHEN** it sends that data as WRITE with the bypass stateid
- **THEN** the WRITE succeeds and the Mac starts no state recovery

#### Scenario: Special-stateid WRITE against deny-write
- **WHEN** another owner holds the file open with deny WRITE and a client WRITEs it, or sets its size, with the anonymous or the bypass stateid
- **THEN** barge answers NFS4ERR_SHARE_DENIED and the file is unchanged

#### Scenario: Special-stateid WRITE in grace
- **WHEN** a grace period started with `barge.deny` present runs and a client WRITEs with the bypass stateid
- **THEN** barge answers NFS4ERR_GRACE

#### Scenario: Named attribute the mode keeps read-only
- **GIVEN** a share squashed to an id whose mode bits on a file allow reading only
- **WHEN** a client WRITEs one of the file's named attributes with the anonymous or the bypass stateid
- **THEN** barge answers NFS4ERR_ACCESS

#### Scenario: A closed open's stateid
- **WHEN** a client WRITEs with the stateid of an open it has closed
- **THEN** barge answers NFS4ERR_BAD_STATEID

## REMOVED Requirements

### Requirement: Special stateids on writes
**Reason**: Merged into "Special stateids", which now covers reads and writes with one set of rules.
**Migration**: None; the behaviour is unchanged and its scenarios moved to "Special stateids".
