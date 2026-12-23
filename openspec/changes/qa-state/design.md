# Design

## Decisions

1. **The connection's own thread writes callbacks.** It only waited for its workers before. The thread that finds a recall due encodes the call into the session's one callback slot, under the server lock, and wakes that thread. A failed write is handled as a closed connection is, so CB_PATH_DOWN and the revocation for a Mac stay as they were. Rejected: a thread for all callbacks, which one client could still block for the others; a write that does not wait, which would leave half a record in the stream.
2. **The slot is freed a lease after the call.** By then the delegation it asked for is revoked anyway. A later reply is recognised by its xid and ignored.
3. **The boot number is the clock's seconds, or one more than the last one stored.** The clock keeps numbers from the running version, which stored none, below the new ones. It is written after the port is bound, so that a second barge on the port changes nothing, and in place with a fixed length, so that a full disk stops no start but the first. If it cannot be written, barge does not start: a repeated verifier loses data without a word.
4. **An unconfirmed restart lives in the owner's own record.** RFC 8881 keeps two records for such an owner. A second record per owner would let anyone fill the table of 64, so the new verifier and client id are a field of the one record, and the last EXCHANGE_ID wins.
5. **OPEN for writing recalls, as nfsd's does.** barge used to wait for the first change, so that a Mac's own reopening of a file it caches cost nothing (dk 1879). That still costs nothing: only other clients' delegations are recalled. The 60 s without new delegations that follow a recall for another's change apply here as well, so that a reader which keeps reopening the file does not hold off the writer. Reclaims (CLAIM_PREVIOUS) recall nothing: the delegations there are then were granted already recalled.
6. **Files are compared by kernel handle and filesystem, not by the whole handle,** which also carries the export. The wire handle stays as it was.

## Risks

- A file two clients write in turn gets no delegations while they do. nfsd behaves the same.
- A client that announces a restart and never confirms it leaves its old state in place as a silent client does: until its lease runs out and somebody needs what it holds.
