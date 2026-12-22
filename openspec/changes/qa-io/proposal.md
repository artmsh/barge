## Why

The tests written from the specs (dk 2088) ended the server, or made it answer wrongly, with ordinary requests of one client: a READ, COPY or named-attribute WRITE at an offset near 2^63 or 2^64, a READ of a FIFO, a READ_PLUS without a session. Other findings are answers the specs left open: replies longer than the session's, operations run behind an EXCHANGE_ID with no session, a named attribute's size set with any stateid, attributes with long names left out of a listing.

## What Changes

- Offsets are checked where they are first used: a READ past the end is OK with no data, a WRITE or COPY past the largest offset is FBIG and leaves the write verifier as it was.
- READ and COPY answer WRONG_TYPE for what is no regular file, without waiting for it.
- No reply is longer than the session's response size. A last READ is cut short; anything else gets REP_TOO_BIG.
- An operation that needs no session has to be the only one in a compound without SEQUENCE.
- A request that can be decoded always gets a status, never a closed connection.
- RESTOREFH restores that there was no current stateid.
- COPY follows RFC 7862 §15.2.3: source range inside the file, regular files only, the stateids' seqids checked, special stateids for the target. ALLOCATE, DEALLOCATE and CLONE take those for their target too.
- SETATTR of a named attribute's size asks the stateid as WRITE does.
- Named attributes of any name length can be listed and opened, and a listing survives removals.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `read-path`: reply size per session, READ past the end and of special files, RESTOREFH.
- `write-path`: the offset range, and what does not move the write verifier.
- `nfsv42-extras`: COPY's range, types and stateids.
- `named-attributes`: names, cookies, SETATTR of size.
- `client-state`: compounds without a session, requests that used to close the connection.
- `access-control`: which operations take the special stateids.

## Impact

- `src/nfs/` (`compound`, `files`, `named`, `extended`, `clients`, `server`), `src/export.zig`, `src/transport.zig`, `src/rpc.zig`.
- Filehandles handed out before stay valid. A listing of named attributes under way during the upgrade starts again or ends early, as its cookies were positions.
- A client that asks COPY for more than the source has, because its idea of the size is old, gets an error where it got a short copy.
