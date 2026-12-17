## Why

The dk 1879 change let a delegation's holder change its own file without recalling it. Its review left gaps (dk 1931):
- the kernel lease was lifted even for changes that break none (RENAME, LINK, REMOVE, chmod, named attributes), so a NAS writer went unseen for longer than needed;
- a holder's REMOVE of the last name kept a delegation on an inode only barge's descriptor kept alive;
- the holder's own-change check compared the change time alone, which on the NAS ticks coarsely;
- the holder's write-back during its own recall got NFS4ERR_DELAY until the lease break timed out;
- COMMIT counted as a change and recalled other clients' delegations;
- a client the directory mode refuses could still force recalls.

## What Changes

- barge lifts its kernel lease only around a holder's change that writes or truncates the file. RENAME, LINK, REMOVE, SETATTR without size and named-attribute changes count as the holder's but keep the lease.
- COMMIT is no change: it fsyncs a read-only descriptor and recalls nothing.
- A holder's REMOVE of the file's last name recalls its delegation, without holding off later grants.
- A notification or sweep is the holder's own, or one barge already counted, only when the inode is as recorded at the grant or after the holder's last change: change time, modification time, link count, mode, owner and group. A notification queued before the grant no longer recalls.
- While the holder's delegation is being recalled, its writes go ahead: barge lets go of its lease for the rest of the recall.
- REMOVE, RENAME and LINK check the directory's mode before they recall anyone's delegation.
- A reclaimed delegation (CLAIM_PREVIOUS) is not granted beside a write open or a change in flight.
- RENAME and REMOVE look up the file they change whether or not a delegation is live, so a grant in between cannot make them count the change on the directory.
- The table of changes in flight grows from 64 to 256 entries; a full table still answers NFS4ERR_DELAY.
- The access-control requirements "Special stateids" and "Special stateids on writes" become one.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `delegations`: which changes lift the lease, what counts as the holder's change, the last-name REMOVE, the write-back during a recall, COMMIT, the permission check before a recall, reclaimed grants.
- `access-control`: the two special-stateid requirements merged, with named-attribute WRITE named.

## Impact

- `src/nfs/delegations.zig`, `src/nfs/server.zig`, `src/nfs/files.zig`, `src/nfs/opens.zig`, `src/nfs/named.zig`, `src/nfs/extended.zig`, `src/tests.zig`.
- Linux builds only for the delegation behaviour; COMMIT's read-only descriptor and type check, and the directory-mode check, apply to both builds.
- `docs/features.md` known limits: the holder's change window, the write-back during a recall.
