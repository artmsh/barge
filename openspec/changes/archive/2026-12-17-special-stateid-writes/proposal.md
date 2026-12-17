## Why

A Mac on the dk 1879 load hung with its processes in state U, after a CLOSE that had gone through cleanly. The macOS client sends the data it still has cached after its last CLOSE, as WRITEs with the all-ones bypass stateid. barge answered NFS4ERR_BAD_STATEID, because WRITE took only an open's stateid. The Mac then ran full state recovery: its CLAIM_PREVIOUS reopen got NFS4ERR_NO_GRACE, and the WRITE kept its bypass stateid and failed again. RFC 8881 §8.2.3 treats the bypass value on WRITE and SETATTR as the anonymous one, and Linux nfsd accepts both on WRITE (`check_special_stateids`).

## What Changes

- WRITE and SETATTR of size accept the anonymous and bypass stateids, as one value: a grace period started with `barge.deny` present answers NFS4ERR_GRACE, and another open that denies write answers NFS4ERR_SHARE_DENIED.
- Such a WRITE gets the data check that other data operations get, since no open asked for write access. SETATTR of size truncates as the client's identity, so the file's mode decides.
- A named-attribute WRITE accepts the two values the same way, and asks the file's mode.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `access-control`: special stateids on WRITE and SETATTR of size (a new requirement), and the mode check WRITE then makes.
- `named-attributes`: which stateids READ and WRITE of a named attribute take.

## Impact

- `src/nfs/extended.zig`, `src/nfs/files.zig`, `src/nfs/named.zig`.
- Linux and macOS builds alike.
- `docs/features.md` gains the origin (dk 1879).
