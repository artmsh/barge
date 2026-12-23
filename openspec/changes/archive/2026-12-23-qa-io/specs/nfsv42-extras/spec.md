## ADDED Requirements

### Requirement: What COPY takes
Source and destination of COPY SHALL be regular files: a named attribute, a FIFO, a socket or a device SHALL answer NFS4ERR_WRONG_TYPE. A source offset, or offset plus count, past the end of the source SHALL answer NFS4ERR_INVAL; a count of 0 is all from the offset to the end. An old or future seqid in either stateid SHALL answer as it does for READ and WRITE.

#### Scenario: Range past the end
- **WHEN** a client copies 11 bytes from 10 bytes before the end of the source
- **THEN** COPY answers NFS4ERR_INVAL and the destination is unchanged

#### Scenario: Named attribute
- **WHEN** a client COPYs to or from a named attribute
- **THEN** COPY answers NFS4ERR_WRONG_TYPE, and the attribute and its file are unchanged
