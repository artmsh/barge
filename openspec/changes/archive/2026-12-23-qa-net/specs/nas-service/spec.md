## ADDED Requirements

### Requirement: Vanished clients
barge SHALL set TCP keepalive on every connection, with the first probe after 5 minutes of silence, so that a connection whose client is gone ends and gives back its threads and memory.

#### Scenario: Client loses power
- **WHEN** a client with an idle connection loses power
- **THEN** barge closes the connection within 10 minutes

### Requirement: Out of descriptors
When a new connection cannot be accepted because descriptors or memory have run out, or because the client is gone again, barge SHALL go on serving the connections it has, SHALL accept new ones once that is possible, and SHALL log the error at most once every 10 s.

#### Scenario: More connections than descriptors
- **WHEN** clients open more connections than barge has descriptors for, and then close them
- **THEN** a client that was connected before is served throughout, and a new one can connect afterwards
