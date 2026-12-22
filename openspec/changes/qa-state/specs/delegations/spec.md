## ADDED Requirements

### Requirement: A callback holds up nobody
Sending a callback SHALL NOT delay any request of another client, however long the callback's receiver leaves its connection unread. A callback not answered within one lease SHALL be given up: later recalls to that client SHALL be sent, and a reply that still comes SHALL be ignored. Linux builds only.

#### Scenario: Holder stops reading
- **GIVEN** client A holds a delegation and reads nothing from its connection, whose buffers are full
- **WHEN** a process on the NAS opens the file for writing
- **THEN** client B's requests are answered as before, and the process goes on when A's delegation is revoked

#### Scenario: Recall after an unanswered one
- **GIVEN** a client that did not answer a CB_RECALL for a lease, and holds a delegation on another file
- **WHEN** that other file is opened for writing on the NAS
- **THEN** the client is sent a CB_RECALL for it

### Requirement: Another client's OPEN recalls first
An OPEN for writing, or with deny READ, of a file another client holds a delegation on SHALL be answered NFS4ERR_DELAY and SHALL recall the delegation (RFC 8881 §10.4). The holder's own OPEN SHALL NOT recall its delegation, and a reclaim (CLAIM_PREVIOUS) SHALL recall none. Linux builds only.

#### Scenario: Another client opens the file for writing
- **GIVEN** client A holds a read delegation on a file
- **WHEN** client B opens the file for writing, or for reading with deny READ
- **THEN** B's OPEN gets NFS4ERR_DELAY, barge recalls A's delegation, and B's retry succeeds once A has returned it and has no open that conflicts

### Requirement: Every name of a file counts
A delegation, a share reservation, a lock and a change SHALL concern the file, through any of its names and any export of its filesystem.

#### Scenario: Hard link in a nested export
- **GIVEN** `/share` and `/share/sub` are exports of one filesystem, and `sub/link` is a hard link to `file`
- **WHEN** client A holds a delegation on `file` and client B changes the mode of `sub/link`
- **THEN** B gets NFS4ERR_DELAY and barge recalls A's delegation

## MODIFIED Requirements

### Requirement: Pending recalls resume after BIND_CONN_TO_SESSION
A recall waiting for a back channel SHALL be sent over the connection the client binds with BIND_CONN_TO_SESSION, starting 20 ms after the bind. It SHALL be sent in the same way over the back channel of a new session the client creates, also when the session it was first sent on is destroyed or replaced before the reply. A recall still unanswered one lease after it began SHALL be revoked.

#### Scenario: Recall after rebind
- **WHEN** a recall is pending and the client binds a new back channel
- **THEN** the recall is sent on it about 20 ms later, and the client returns the delegation

#### Scenario: New session instead of a rebind
- **WHEN** a recall is pending and the client creates a new session with a back channel
- **THEN** the recall is sent on that session

### Requirement: Stale-session recall rejections free immediately
A CB_RECALL rejected with BADHANDLE or BAD_STATEID after the granting OPEN's session slot has moved on SHALL be freed, not kept as revoked, when it is revoked a lease later. A BADHANDLE for an inode with no links left SHALL free the delegation it answers for at once, and no other.

#### Scenario: Client already forgot the delegation
- **WHEN** the client answers CB_RECALL with BAD_STATEID after a later request on the OPEN's slot
- **THEN** a lease later the delegation is freed rather than parked, and no `0x40` is announced for it

#### Scenario: Two recalls, one rejected
- **GIVEN** a client accepted the recall for a file that has been removed, and has not returned the delegation yet
- **WHEN** it answers the recall for another file with BADHANDLE
- **THEN** its DELEGRETURN for the first still succeeds

### Requirement: Another client's change recalls first
A change through barge to a delegated file, by a client that does not hold the delegation, SHALL be answered NFS4ERR_DELAY and SHALL recall the delegation, also when the change breaks no lease (RENAME, LINK, REMOVE, SETATTR of mode or times, a named-attribute change). OPEN SHALL grant no delegation while any client's change to the file runs, nor for a while after a recall for another's change or OPEN. Linux builds only.

#### Scenario: Another client renames the file
- **GIVEN** client A holds a read delegation on a file and is not changing it
- **WHEN** client B renames the file
- **THEN** B's RENAME gets NFS4ERR_DELAY, barge recalls A's delegation, and B's retry succeeds once A has returned it

#### Scenario: Two holders
- **GIVEN** clients A and C each hold a read delegation on a file
- **WHEN** A opens it for writing
- **THEN** the OPEN gets NFS4ERR_DELAY and barge recalls C's delegation; once C has returned it, A's retry succeeds and A keeps its delegation

#### Scenario: Read open during a write-back
- **GIVEN** a client's WRITE with the bypass stateid to a file is running
- **WHEN** a client opens the file for reading
- **THEN** OPEN returns no delegation

#### Scenario: A reader that keeps reopening
- **GIVEN** client A opens, reads and closes a file over and over, and holds a delegation on it
- **WHEN** client B removes the file, and A returns the recalled delegation and opens the file again
- **THEN** A's new OPEN gets no delegation, and B's retried REMOVE succeeds

### Requirement: Only real changes recall
COMMIT SHALL recall no delegation: it changes no data. A REMOVE, RENAME or LINK that the directory's mode bits refuse the client SHALL get NFS4ERR_ACCESS, and one whose directory handle is no directory NFS4ERR_NOTDIR, before any recall; so SHALL a RENAME of a name that does not exist get NFS4ERR_NOENT. The sticky bit and ACLs are left to the kernel, after the recall. The NFS4ERR_ACCESS answer applies to both builds; delegations exist in Linux builds only.

#### Scenario: Another client's COMMIT
- **WHEN** client B sends COMMIT for a file client A holds a delegation on
- **THEN** the COMMIT succeeds and A's delegation stays held

#### Scenario: REMOVE the directory refuses
- **GIVEN** client A holds a delegation on a file in a directory whose mode lets client B only read and search it
- **WHEN** B removes the file
- **THEN** B gets NFS4ERR_ACCESS and A's delegation stays held

#### Scenario: RENAME of nothing
- **GIVEN** client A holds a delegation on `f`
- **WHEN** client B renames `missing` to `f`
- **THEN** B gets NFS4ERR_NOENT and A's delegation stays held
