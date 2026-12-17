## Why

A Mac mounting barge without `namedattr` hung (dk 1879, Forgejo barge#34). Its processes blocked in `open()`, then the soft mount returned EIO. Two reproductions on an isolated barge with one Mac connected showed the same trigger:

- barge gave a read delegation to an OPEN that upgraded an open which already had write access. macOS uses one open owner for all of a user's processes, so a reader and a writer of the same `._` file share that open.
- The holder's next WRITE broke barge's own kernel lease, and barge recalled the delegation from the client that was writing.

What happened next differed between the runs:

- **Run 1.** A re-open under the delegation (CLAIM_DELEG_CUR_FH) crossed the Mac's own DELEGRETURN and got BAD_STATEID. The Mac then stopped opening files on that mount.
- **Run 2.** The Mac downgraded its open to read-only and kept writing with it. barge answered NFS4ERR_OPENMODE in a loop.

## What Changes

- No read delegation while any open of the file has write access, from any client. This includes the open that the OPEN upgrades.
- A change the holder makes through barge does not recall its own delegation, as Linux nfsd's `lm_breaker_owns_lease` arranges. The changes covered are WRITE, COMMIT, COPY or CLONE into the file, ALLOCATE, DEALLOCATE, SETATTR, an OPEN that truncates it, and RENAME, REMOVE or LINK of it. On a `namedattr` mount they also include creating or truncating one of its named attributes with OPEN, a named-attribute WRITE, SETATTR of a named attribute's size, and REMOVE or RENAME of a named attribute: each one changes the file's ctime.
- Another client's change to such a file is answered NFS4ERR_DELAY and recalls the delegation first, as nfsd does, also for changes that break no lease (RENAME, LINK, REMOVE, SETATTR of mode). OPEN grants no delegation on a file while any client's change to it runs.
- A NAS rename, unlink or attribute change that lands inside the holder's change counts as the holder's: the known limit of the change window.
- A NAS-side writer that still has the file open when the holder's change ends recalls the delegation.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `delegations`: grant conditions and recall triggers.

## Impact

- `src/nfs/delegations.zig`, `src/nfs/opens.zig`, `src/nfs/files.zig`, `src/nfs/extended.zig`, `src/nfs/named.zig`, `src/nfs/compound.zig`, `src/nfs/server.zig`.
- Linux builds only: a macOS build grants no delegations.
- `docs/features.md` gains the origin (dk 1879) and the known limit of the holder's change window.
