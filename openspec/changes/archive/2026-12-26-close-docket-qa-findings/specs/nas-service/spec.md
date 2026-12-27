## MODIFIED Requirements

### Requirement: Vanished clients
barge SHALL set TCP keepalive on every connection, with the first probe after 5 minutes of silence, so that a connection whose client is gone ends and gives back its threads and memory.

#### Scenario: Client loses power
- **WHEN** a client with an idle connection loses power
- **THEN** barge closes the connection within 10 minutes

A pending callback SHALL count as held output for the stalled writer deadline.

#### Scenario: Callback client stops reading
- **WHEN** the socket makes no progress for the reply timeout with a callback waiting
- **THEN** barge closes the connection
