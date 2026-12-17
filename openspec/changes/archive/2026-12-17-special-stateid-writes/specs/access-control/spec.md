## MODIFIED Requirements

### Requirement: Owner override on data operations
On a squashed export, the data checks (READ, READ_PLUS, SEEK, the COPY/CLONE source, ALLOCATE, DEALLOCATE, the CLONE target, and WRITE with the anonymous or bypass stateid) SHALL pass for the file's owner whatever the mode, and for anyone else execute permission SHALL count as read. Directory and named-attribute checks and OPEN SHALL get no override. WRITE with an open's or a lock's stateid SHALL rely on that open's write access and SHALL do no mode check.

#### Scenario: Mode 0 after open
- **WHEN** the owner chmods an open file to 0 and keeps reading and writing it
- **THEN** READ and WRITE succeed

#### Scenario: Special-stateid WRITE to a file the client may only read
- **GIVEN** a squashed export whose client identity has only read permission on a file
- **WHEN** the client sends WRITE to it with the bypass stateid
- **THEN** barge answers NFS4ERR_ACCESS and the file is unchanged

## ADDED Requirements

### Requirement: Special stateids on writes
WRITE and SETATTR of size SHALL accept the anonymous and the bypass stateid and treat them alike (RFC 8881 §8.2.3). A deny-write open of the file SHALL refuse them with NFS4ERR_SHARE_DENIED, and a grace period started with `barge.deny` present SHALL answer NFS4ERR_GRACE. Any other stateid that is not an open's or a lock's, the one CLOSE leaves included, SHALL stay NFS4ERR_BAD_STATEID.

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

#### Scenario: A closed open's stateid
- **WHEN** a client WRITEs with the stateid of an open it has closed
- **THEN** barge answers NFS4ERR_BAD_STATEID
