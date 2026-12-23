## ADDED Requirements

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

## MODIFIED Requirements

### Requirement: False retries detected
A request on the same slot and sequence id with different arguments SHALL get NFS4ERR_SEQ_FALSE_RETRY. The highest slot id of its SEQUENCE SHALL NOT count as a difference.

#### Scenario: Reused sequence
- **WHEN** a client sends a different compound on a slot and sequence id already used
- **THEN** barge answers SEQ_FALSE_RETRY

#### Scenario: Linux resends after a reset
- **WHEN** a Linux client sends a RENAME again on a new connection, and its highest slot has changed since
- **THEN** it gets the first reply, and the RENAME does not run twice
