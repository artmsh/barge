## ADDED Requirements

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
