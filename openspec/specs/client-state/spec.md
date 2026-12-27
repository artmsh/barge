# client-state Specification

## Purpose

Per-client state that stays correct when clients retransmit, pause, vanish, or mount many times: the reply cache, the client table, leases and courtesy, opens, and files removed while open.

## Requirements

### Requirement: Session slot reply cache
Each session SHALL have up to 64 slots: the client's request, capped by the server limit. A retry on the same slot and sequence id with the same arguments SHALL NOT run again. It SHALL get the cached reply if the original set `cachethis`, and NFS4ERR_RETRY_UNCACHED_REP otherwise. A `cachethis` reply over the negotiated cache limit (at most 4 KiB) SHALL get NFS4ERR_REP_TOO_BIG_TO_CACHE.

#### Scenario: Resend of a cached CLOSE
- **WHEN** a client resends a CLOSE sent with `cachethis` on the same slot and sequence id
- **THEN** it receives the cached reply and the close is not run twice

#### Scenario: Resend without cachethis
- **WHEN** a client resends a compound sent without `cachethis`
- **THEN** it gets SEQUENCE followed by RETRY_UNCACHED_REP, and nothing runs twice

#### Scenario: Small negotiated cache
- **WHEN** the client requests a 96-byte cache and asks to cache a larger OPEN create or READ
- **THEN** the reply reports REP_TOO_BIG_TO_CACHE and a retry gets the same refusal without any file creation

### Requirement: False retries detected
A request on the same slot and sequence id with different arguments SHALL get NFS4ERR_SEQ_FALSE_RETRY. The highest slot id of its SEQUENCE SHALL NOT count as a difference.

#### Scenario: Reused sequence
- **WHEN** a client sends a different compound on a slot and sequence id already used
- **THEN** barge answers SEQ_FALSE_RETRY

#### Scenario: Linux resends after a reset
- **WHEN** a Linux client sends a RENAME again on a new connection, and its highest slot has changed since
- **THEN** it gets the first reply, and the RENAME does not run twice

### Requirement: Aborted compounds give their slot back
A compound that aborts after SEQUENCE without producing a reply (for example, undecodable arguments) SHALL return its slot to its previous state, so that a retry with the same sequence id runs.

#### Scenario: Garbage arguments
- **WHEN** a compound's arguments after SEQUENCE cannot be decoded
- **THEN** a retry with the same slot and sequence id is executed, not answered SEQ_MISORDERED

### Requirement: CREATE_SESSION replay
The reply to CREATE_SESSION SHALL be kept and SHALL outlive DESTROY_SESSION, so that a retransmitted CREATE_SESSION gets the same reply bytes and session id.

#### Scenario: Lost CREATE_SESSION reply
- **WHEN** a client retransmits CREATE_SESSION with the same sequence id
- **THEN** it receives the same reply and session id

### Requirement: 64 concurrent client owners
barge SHALL keep a separate record and session for each client owner, up to 64 owners. A 65th owner SHALL get NFS4ERR_RESOURCE unless a courtesy client can be released. An active client SHALL never be evicted for a new one.

#### Scenario: Many Mac mounts
- **WHEN** one Mac mounts the NAS several times, each with a new client id
- **THEN** every mount succeeds while there are fewer than 64 owners

#### Scenario: Table full of active clients
- **WHEN** 64 active clients exist and a new owner sends EXCHANGE_ID
- **THEN** it gets NFS4ERR_RESOURCE and no active client is affected

### Requirement: Lease renewal
The lease SHALL be 90 s by default and configurable. A SEQUENCE that succeeds or is replayed SHALL renew it. A SEQUENCE that fails (BADSLOT, SEQ_MISORDERED, SEQ_FALSE_RETRY, DELAY) SHALL NOT.

#### Scenario: Active client
- **WHEN** a client sends SEQUENCE at least once per lease
- **THEN** its state never lapses

### Requirement: Courtesy clients
A client whose lease lapses SHALL become a courtesy client that keeps its record, session, opens and delegations. Its next SEQUENCE SHALL revive them. A courtesy client's delegation SHALL still be revoked if its recall goes unanswered for a lease.

#### Scenario: Laptop sleeps for an hour
- **WHEN** a client holding opens is silent for an hour and then sends SEQUENCE
- **THEN** its session and opens are valid

### Requirement: Courtesy release policy
A courtesy client that holds no opens or delegations SHALL be released after ten leases. One that holds opens or delegations SHALL be released only when another client needs what it holds (below).

#### Scenario: Idle empty client
- **WHEN** a courtesy client holding nothing stays silent for ten leases
- **THEN** it is released

### Requirement: Courtesy clients yield to others
- A new owner that needs a record SHALL take the courtesy client with the fewest opens, breaking ties by longest idle time.
- Another client's LOCK, LOCKT or OPEN that a courtesy client's lock or share reservation would refuse SHALL release that courtesy client first.
- An OPEN or LOCK that finds the open, lock-state or range table full SHALL release the longest-idle courtesy client that holds a slot in it.

#### Scenario: Conflicting share reservation
- **WHEN** a client's OPEN conflicts with a deny reservation held by a courtesy client
- **THEN** the courtesy client is released and the OPEN succeeds

### Requirement: Session ids are unguessable
A session id SHALL be the client id followed by eight random bytes.

#### Scenario: Guessing a session
- **WHEN** a host sends BIND_CONN_TO_SESSION with another client's id and a guessed suffix
- **THEN** barge answers NFS4ERR_BADSESSION

### Requirement: Open upgrade
A second OPEN of a file by the same open owner SHALL upgrade the existing open (RFC 8881 §9.9), so that one CLOSE ends it.

#### Scenario: Reopen then close
- **WHEN** an owner opens a file twice and closes it once
- **THEN** no open remains for that owner and file

### Requirement: DESTROY_CLIENTID refuses while busy
DESTROY_CLIENTID SHALL answer NFS4ERR_CLIENTID_BUSY while the client still has a session, opens or delegations.

#### Scenario: Unmount order
- **WHEN** a client sends DESTROY_CLIENTID with a session still open
- **THEN** barge answers CLIENTID_BUSY

### Requirement: Open table capacity
The open table SHALL hold 1,024 opens.

#### Scenario: Media scan
- **WHEN** a Linux media scanner holds several hundred files open across processes
- **THEN** every OPEN succeeds

### Requirement: Files removed while open
An open or delegated file SHALL stay usable after its last link is removed. PUTFH SHALL accept its handle, and READ, WRITE, GETATTR (reporting `numlinks` 0), OPEN_DOWNGRADE, LOCKU, DELEGRETURN and CLOSE SHALL succeed until the last close or return.

#### Scenario: rm while reading
- **WHEN** a file a client has open is unlinked on the NAS
- **THEN** the client keeps reading it, GETATTR reports `numlinks` 0, and CLOSE succeeds

#### Scenario: After the last close
- **WHEN** the last open of an unlinked file is closed
- **THEN** PUTFH of its handle answers NFS4ERR_STALE

### Requirement: Operations without a session run alone
In a compound that does not start with SEQUENCE, EXCHANGE_ID, CREATE_SESSION, BIND_CONN_TO_SESSION, DESTROY_SESSION or DESTROY_CLIENTID SHALL be the only operation; with others behind it, it SHALL answer NFS4ERR_NOT_ONLY_OP and nothing SHALL run. Any other operation there SHALL answer NFS4ERR_OP_NOT_IN_SESSION, and a number the protocol does not define NFS4ERR_OP_ILLEGAL.

#### Scenario: REMOVE behind EXCHANGE_ID
- **WHEN** a client sends EXCHANGE_ID, PUTROOTFH and REMOVE in one compound
- **THEN** barge answers NFS4ERR_NOT_ONLY_OP, and neither the client nor the removal is recorded

### Requirement: Every request gets an answer
A compound barge can decode SHALL be answered with a status, not by closing the connection, except where data already announced cannot be sent. When the reply cannot hold even an error behind SEQUENCE, SEQUENCE SHALL answer NFS4ERR_REP_TOO_BIG, or NFS4ERR_REP_TOO_BIG_TO_CACHE when it does not fit the slot's cache, and SHALL NOT use up the slot's sequence id.

#### Scenario: Long tag
- **WHEN** a client sends a compound with a 5000-byte tag
- **THEN** SEQUENCE answers NFS4ERR_REP_TOO_BIG_TO_CACHE, nothing runs, and the connection stays usable

### Requirement: RPCSEC_GSS refused
barge has AUTH_SYS alone. EXCHANGE_ID with SP4_MACH_CRED SHALL answer NFS4ERR_INVAL, and with SP4_SSV NFS4ERR_ENCR_ALG_UNSUPP. CREATE_SESSION whose callbacks offer RPCSEC_GSS only SHALL answer NFS4ERR_ENCR_ALG_UNSUPP.

#### Scenario: Kerberos callbacks
- **WHEN** a client offers RPCSEC_GSS as the only callback security
- **THEN** CREATE_SESSION answers NFS4ERR_ENCR_ALG_UNSUPP and the connection stays usable

### Requirement: A client's restart is confirmed by CREATE_SESSION
An EXCHANGE_ID from a known owner with another verifier SHALL return a new client id and SHALL leave the owner's session, opens, locks and delegations as they are until a CREATE_SESSION uses the new id (RFC 8881 §18.35.4, case 5); they SHALL be released then. An owner SHALL take one of the 64 records however many such requests come in its name.

#### Scenario: Laptop restarts
- **WHEN** a client comes back with another verifier and creates a session with the client id it is given
- **THEN** what it held before the restart is released

#### Scenario: Somebody else uses the name
- **GIVEN** a client with a file open
- **WHEN** another host sends EXCHANGE_ID with that client's owner and another verifier, and nothing more
- **THEN** the client's session and its open stay valid

### Requirement: Unusable requests are refused by name
CREATE_SESSION whose fore channel cannot carry a SEQUENCE and its reply SHALL get NFS4ERR_TOOSMALL, and one for no operations or no slots NFS4ERR_INVAL. OPEN whose access is neither READ, WRITE nor BOTH SHALL get NFS4ERR_INVAL. Operation 10044 SHALL be answered as an unknown operation is, with OP_ILLEGAL.

#### Scenario: Session for empty replies
- **WHEN** a client asks for a session with a maximum response size of 0
- **THEN** barge answers NFS4ERR_TOOSMALL and creates none
