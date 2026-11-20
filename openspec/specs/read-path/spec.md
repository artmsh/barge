# read-path Specification

## Purpose

Reading from the NAS in as few round trips and as few copies as the client and the single core allow, from large media files to batches of small ones.

## Requirements

### Requirement: Grant the client's transfer sizes
CREATE_SESSION SHALL grant the request and response sizes the client asks for, up to 1 MiB + 4 KiB. `maxread` and the READ count limit SHALL be the server's response limit minus 4 KiB (1 MiB), the same for every session.

#### Scenario: 1 MiB reads
- **WHEN** a client asks for 1 MiB + 4 KiB request and response sizes
- **THEN** the session grants them, and a 1 MiB READ is answered in one reply

#### Scenario: maxread
- **WHEN** a client reads `maxread` with GETATTR
- **THEN** it is 1 MiB

### Requirement: Zero-copy READ
When READ is the last operation in a compound whose reply is not cached, barge SHALL send the file data with `sendfile` rather than copying it through user space.

#### Scenario: Bulk read
- **WHEN** a client reads a large file with READ as the compound's last operation
- **THEN** the data is sent by `sendfile` and arrives intact

### Requirement: Files larger than 2 GiB
Every open that reads or writes file data SHALL request `O_LARGEFILE`, so that files of 2 GiB and more can be read and written on the 32-bit NAS.

#### Scenario: 4 GiB file
- **WHEN** a client writes data at offsets up to 4 GiB and reads it back
- **THEN** no READ answers NOENT, no WRITE answers FBIG, and the content matches

### Requirement: File shrinking mid-send
If a file shrinks while its data is being sent, barge SHALL close the connection rather than pad the reply, and SHALL release the session slot so that the client's retry runs.

#### Scenario: Truncation during READ
- **WHEN** the file is truncated while a READ's `sendfile` is in progress
- **THEN** the connection is closed, and the client's retransmission after reconnecting is executed, not answered from cache

### Requirement: Worker threads per connection
Each connection SHALL be served by a configurable number of worker threads (default 4), so that requests waiting on I/O overlap.

#### Scenario: Default workers
- **WHEN** barge starts without a worker count
- **THEN** each connection is served by 4 workers

### Requirement: No Nagle delay
Every accepted connection SHALL set `TCP_NODELAY`.

#### Scenario: Small file read
- **WHEN** a client reads a small file whose reply is a header followed by `sendfile` data
- **THEN** the reply is not held back by Nagle's algorithm waiting for a delayed ACK

### Requirement: Large compounds
A COMPOUND SHALL accept up to 256 operations, within the session's negotiated limits.

#### Scenario: 63 files per compound
- **WHEN** a client sends SEQUENCE, PUTFH and SAVEFH, then OPEN, READ, CLOSE and RESTOREFH for each of 63 files (255 operations)
- **THEN** all operations run and the reply carries each file's data

### Requirement: Current stateid
barge SHALL support the current stateid (RFC 8881 §16.2.3.1.2), so that OPEN, READ and CLOSE can share one compound.

#### Scenario: OPEN-READ-CLOSE
- **WHEN** a compound has OPEN, then READ and CLOSE using the current stateid
- **THEN** READ and CLOSE act on the stateid that OPEN returned

### Requirement: Oversized reply cut at the overflowing operation
When a compound's reply would exceed the server's response buffer, barge SHALL end the reply at the operation that overflowed and SHALL keep the connection open. That operation SHALL answer NFS4ERR_REP_TOO_BIG, or NFS4ERR_REP_TOO_BIG_TO_CACHE when `cachethis` is set. A READ that is not last SHALL be refused when the room left is less than its requested count.

#### Scenario: Batch too big
- **WHEN** the 40th READ of a compound would overflow the reply
- **THEN** results 1–39 are returned, the 40th answers REP_TOO_BIG, and the connection stays usable
