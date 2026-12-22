## ADDED Requirements

### Requirement: A refused OPEN changes nothing
An OPEN of an existing file with size 0 SHALL truncate it only when the OPEN succeeds. One that is answered with an error, NFS4ERR_DELAY included, SHALL leave the file's data and the owner's open as they were. The same holds for a named attribute.

#### Scenario: Truncating OPEN against a deny reservation
- **GIVEN** client A has a file open with deny WRITE
- **WHEN** client B opens it for writing with size 0
- **THEN** B gets NFS4ERR_SHARE_DENIED and the file keeps its data
