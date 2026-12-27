## MODIFIED Requirements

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
