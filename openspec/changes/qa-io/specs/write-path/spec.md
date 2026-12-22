## ADDED Requirements

### Requirement: Largest offset
A WRITE or COPY that would end past offset 2^63 - 1 SHALL answer NFS4ERR_FBIG and SHALL write nothing.

#### Scenario: WRITE at 2^64 - 1
- **WHEN** a client WRITEs five bytes at offset 2^63 - 1, 2^63 or 2^64 - 1
- **THEN** barge answers NFS4ERR_FBIG, and the file and the write verifier are unchanged

## MODIFIED Requirements

### Requirement: Write verifier moves on failure
Any failed write, copy or sync, other than one failing with DELAY or STALE, or refused before it reached the file, SHALL change the write verifier's failure half and keep its boot half. Clients then resend UNSTABLE data instead of trusting a later COMMIT.

#### Scenario: Failed fsync
- **WHEN** a COMMIT's fsync fails and the client retries COMMIT
- **THEN** the verifier differs from the one returned by its earlier UNSTABLE WRITEs
