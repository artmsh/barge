# Design

## Context

A filehandle holds at most 128 bytes, is signed under barge's key, and for a named attribute carried the attribute's name.

## Decisions

1. **A long name is replaced by its digest.** The name goes into the handle when it fits, so existing handles are unchanged. Otherwise the handle has a marker of its own and a 128-bit SipHash of the name under barge's key, and barge finds the name by listing the file's attributes. Cost: one listing per operation on such a handle, and none for the short names a Mac uses. A table of names would not survive a restart.
2. **A cookie is a 63-bit hash of the name,** and a listing is sorted by it, so removing an attribute moves no other. It comes from the 128-bit hash and not from the one that signs handles: a client chooses the name, and would otherwise be shown the signature of any handle it writes as a name.
3. **An operation leaves 16 bytes free behind it,** unless it is the last, for the error of the next one, as nfsd does. The limit is the session's, taken at SEQUENCE.
4. **SEQUENCE refuses a reply that cannot fit before the slot moves.** A 5000-byte tag alone fills the slot's cache; the request has not run and can be sent again.
5. **COPY past the end is INVAL, as the RFC says,** where nfsd copies less. The Linux client cuts the range to the size it knows before it asks.
6. **Files are opened `O_NONBLOCK` for reading.** The type is checked after the open, which adds no system call to a READ. An open that meets another process's write lease answers DELAY instead of waiting.

## Risks

- An operation that changes something runs before its result is found not to fit: the client gets REP_TOO_BIG for an OPEN or REMOVE that was done. Its result is smaller than the room left except with a session of a few hundred bytes or a long GETATTR before it.
- A holder whose delegation is being recalled and whose CLONE the filesystem refuses loses barge's guard on the file, as if it had written: the target must be open for writing to ask. A NAS writer then need not wait for the recall. The special stateids make this reachable without an open for writing.
- Two names of one file with the same cookie would cost a listing one of them, a chance of one in 2^63 for each pair.
