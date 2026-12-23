## Why

The QA run of dk 2088 compared barge's client state, locks, restarts and delegations with RFC 8881. The worst case stopped the server for everyone: a client that stopped reading its connection blocked a CB_RECALL that was written under the server lock. A restart within one second of the last start, or after the clock was set back, repeated the client ids, stateids and write verifier of the last start, so a client could take lost writes for written ones. An OPEN that was refused had already emptied the file. Anyone who knew a client's owner string could drop its opens and locks with one EXCHANGE_ID.

## What Changes

- Callbacks are written without holding up any other request, and a callback nobody answers no longer stops the later ones.
- Each start has a number larger than any before it, kept in `barge.boot`.
- OPEN for writing, or with deny READ, recalls other clients' read delegations and answers NFS4ERR_DELAY meanwhile. Before, the first left them in place until the WRITE and the second was refused with SHARE_DENIED.
- A recall goes on with the next session's back channel; it reaches a file through any of its names, in a nested export too.
- An OPEN that truncates does so only once nothing can refuse it.
- A new verifier in EXCHANGE_ID drops nothing before CREATE_SESSION confirms the new client id.
- Grace ends with the RECLAIM_COMPLETE of a recorded client that restarted meanwhile. `barge.deny` is written again for a longer lease.
- Locks on the last byte a file can have; lock states per open; LOCKT refuses directories and symbolic links; seqids are checked in FREE_STATEID and delegation stateids.
- Arguments the RFC calls invalid are refused: OPEN for no access, operation 10044, a session too small for a SEQUENCE.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `delegations`: what recalls, how callbacks are sent, what an unanswered one and a new session mean.
- `restart-recovery`: the boot number; which claims are never supported; when grace ends; `barge.deny` and its lease.
- `client-state`: a client's restart; sessions that are too small.
- `locking`: ranges, lock-owners, LOCKT, old stateids.
- `write-path`: a refused OPEN leaves the file as it was.

## Impact

- `src/nfs/{clients,opens,locks,delegations,recovery,server}.zig`, `src/main.zig`, `src/transport.zig`, and a few lines in `src/exports.zig` and `src/nfs/{compound,files,extended,attributes}.zig`.
- A new file `barge.boot` in the state directory. An upgrade needs nothing: client records and handles stay valid. A downgrade ignores the file.
- A Mac or Linux client that opens a file for writing while another client caches it now waits for the recall at the OPEN instead of at the first WRITE.
