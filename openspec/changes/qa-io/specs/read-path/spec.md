## ADDED Requirements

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

## MODIFIED Requirements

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

### Requirement: Current stateid
barge SHALL support the current stateid (RFC 8881 §16.2.3.1.2), so that OPEN, READ and CLOSE can share one compound. SAVEFH and RESTOREFH SHALL save and restore it with the filehandle, and restore that there was none.

#### Scenario: OPEN-READ-CLOSE
- **WHEN** a compound has OPEN, then READ and CLOSE using the current stateid
- **THEN** READ and CLOSE act on the stateid that OPEN returned

#### Scenario: Restored without a stateid
- **WHEN** a compound saves a filehandle found by LOOKUP, opens another file, sends RESTOREFH, and READs with the current stateid
- **THEN** the READ answers NFS4ERR_BAD_STATEID

### Requirement: Oversized reply cut at the overflowing operation
When a compound's reply would exceed the session's response size, barge SHALL end the reply at the operation that overflowed and SHALL keep the connection open. That operation SHALL answer NFS4ERR_REP_TOO_BIG, or NFS4ERR_REP_TOO_BIG_TO_CACHE when `cachethis` is set. An operation that the client's minor version does not have SHALL answer OP_ILLEGAL here too.

#### Scenario: Batch too big
- **WHEN** the 40th READ of a compound would overflow the reply
- **THEN** results 1–39 are returned, the 40th answers REP_TOO_BIG, and the connection stays usable

#### Scenario: A few bytes left
- **WHEN** an operation leaves less room than the next one's result needs
- **THEN** the next one answers REP_TOO_BIG, and the connection stays usable
