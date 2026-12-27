# read-path Specification

## Purpose

Reading from the NAS in as few round trips and as few copies as the client and the single core allow, from large media files to batches of small ones.

## Requirements

### Requirement: Grant the client's transfer sizes
CREATE_SESSION SHALL grant the request and response sizes the client asks for, up to 1 MiB + 4 KiB. `maxread` and the READ count limit SHALL be the server's response limit minus 4 KiB (1 MiB), the same for every session. No reply, its RPC header included, SHALL be longer than the response size its session was granted.

#### Scenario: 1 MiB reads
- **WHEN** a client asks for 1 MiB + 4 KiB request and response sizes
- **THEN** the session grants them, and a 1 MiB READ is answered in one reply

#### Scenario: maxread
- **WHEN** a client reads `maxread` with GETATTR
- **THEN** it is 1 MiB

#### Scenario: Session with small replies
- **GIVEN** a session granted 64 KiB responses
- **WHEN** its client sends a 1 MiB READ as the last operation
- **THEN** the reply is no longer than 64 KiB, carries fewer bytes than asked, and does not set eof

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
barge SHALL support the current stateid (RFC 8881 §16.2.3.1.2), so that OPEN, READ and CLOSE can share one compound. SAVEFH and RESTOREFH SHALL save and restore it with the filehandle, and restore that there was none.

#### Scenario: OPEN-READ-CLOSE
- **WHEN** a compound has OPEN, then READ and CLOSE using the current stateid
- **THEN** READ and CLOSE act on the stateid that OPEN returned

#### Scenario: Restored without a stateid
- **WHEN** a compound saves a filehandle found by LOOKUP, opens another file, sends RESTOREFH, and READs with the current stateid
- **THEN** the READ answers NFS4ERR_BAD_STATEID

### Requirement: Oversized reply cut at the overflowing operation
When a compound's reply would exceed the session's response size, barge SHALL end the reply at the operation that overflowed and SHALL keep the connection open. That operation SHALL answer NFS4ERR_REP_TOO_BIG, or NFS4ERR_REP_TOO_BIG_TO_CACHE when `cachethis` is set. Before dispatching a mutation barge SHALL reserve room for its success result in the session reply and, when requested, in the replay cache. An operation that the client's minor version does not have SHALL answer OP_ILLEGAL here too.

#### Scenario: Batch too big
- **WHEN** the 40th READ of a compound would overflow the reply
- **THEN** results 1–39 are returned, the 40th answers REP_TOO_BIG, and the connection stays usable

#### Scenario: A few bytes left
- **WHEN** an operation leaves less room than the next one's result needs
- **THEN** the next one answers REP_TOO_BIG, and the connection stays usable

#### Scenario: OPEN create cannot fit
- **WHEN** there is insufficient room for an OPEN result
- **THEN** the operation fails with the size error without creating the file or granting state

### Requirement: READ past the end
READ at an offset at or past the end of the file, up to the largest a client can send, SHALL answer OK with no data and eof set.

#### Scenario: Offset 2^64 - 1
- **WHEN** a client READs a file at offset 2^63 or 2^64 - 1, as the last operation or not
- **THEN** the reply is OK with 0 bytes and eof

### Requirement: READ of special files
READ of a FIFO, a socket or a device SHALL answer NFS4ERR_WRONG_TYPE at once, whether or not another process has it open.

#### Scenario: FIFO without a writer
- **WHEN** a client sends as many READs of a FIFO as its connection has workers
- **THEN** each answers NFS4ERR_WRONG_TYPE, and the next request is served

### Requirement: READ within the room left
A READ that is not last, or is cached, SHALL be refused when the reply has less room left than the bytes the file has for it, whatever count it asks for. A READ that is last and not cached SHALL return the bytes there is room for, and SHALL be refused only when there is room for none.

#### Scenario: Short file on a small session
- **GIVEN** a session with 64 KiB replies
- **WHEN** a READ of 1 MiB on a file of 1 byte is followed by another operation
- **THEN** both succeed, and the READ returns the byte

### Requirement: A stalled client does not stop the others
A client that stops in the middle of a request, or stops reading its replies, SHALL NOT keep another client from being answered, however many connections it has. Of the request-and-reply buffers that all connections share, one connection SHALL leave at least two to the others, and the connections of one address together at least one, unless `BARGE_BUFFERS` is smaller than that. `BARGE_BUFFERS` 0 SHALL mean two more than `BARGE_WORKERS`.

#### Scenario: A laptop sleeps in the middle of a read
- **WHEN** a client asks for 8 READs of 1 MiB and stops reading
- **THEN** another client is answered within 1 s

#### Scenario: Requests that never end
- **WHEN** a client has 8 connections that each stop in the middle of a 1 MiB WRITE
- **THEN** a client at another address is answered within 1 s

### Requirement: Time limit on a held shared buffer
When a connection holds a shared buffer and no byte of the request or reply has moved for 10 s, barge SHALL close that connection within 30 s. It SHALL NOT close a connection for being slow while bytes move, or while the connection holds no shared buffer.

#### Scenario: Half a WRITE
- **WHEN** a client stops in the middle of a 1 MiB WRITE
- **THEN** barge closes the connection

#### Scenario: Slow link
- **WHEN** a WRITE takes longer than 10 s to arrive, with some bytes every second
- **THEN** it is carried out and answered

#### Scenario: Paused player
- **WHEN** a client leaves the reply of a bulk READ unread for a minute and then reads on
- **THEN** it gets the whole reply on the same connection
