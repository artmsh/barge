## Context

barge guards each read delegation with a kernel read lease (`F_SETLEASE F_RDLCK`) on a descriptor it keeps open. It also keeps an inotify watch (`IN_ATTRIB | IN_MOVE_SELF`) and runs a ctime sweep. barge opens every write descriptor with `O_NONBLOCK`, so a delegated file answers EWOULDBLOCK (NFS4ERR_DELAY) and the kernel breaks the lease. The kernel cannot tell whose write it is, so the holder's own WRITE recalls its own delegation. Linux nfsd avoids this with `lm_breaker_owns_lease`. A userspace lease has no such hook.

The open table is the only place that knows about NFS write opens: barge holds no write descriptor between WRITEs. So the kernel's refusal to lease a file that is open for writing never sees them.

## Goals / Non-Goals

**Goals:**
- No delegation alongside a write open (dk 1879 run 1 and run 2).
- The holder's own changes through barge send no recall: no lease break, no inotify event, no ctime difference.
- NAS writers and other clients still recall.

**Non-Goals:**
- Accepting a CLAIM_DELEG_CUR open whose delegation the client has just returned (fix 3 in dk 1879). That works around client behaviour. Once self-recalls are gone, the race needs a recall from elsewhere while the Mac is busy reopening.
- Write delegations.

## Decisions

### Grant check from the open table
After the OPEN has upgraded or allocated its slot, scan `opens` for the same handle with access bit `0x2`. Any hit means no delegation. The scan covers the upgraded slot, other owners and other clients. It runs under the lock that OPEN already holds.

### The holder's change lifts the lease and puts it back
A helper runs around each change a client makes through barge:

1. **Before the syscall, under the lock.**
   - Another client's delegation on the file whose lease is lifted: barge recalls it (if held) and answers NFS4ERR_DELAY, because nothing else would stop the writer.
   - The caller's own held delegation: its count of changes in flight goes up. On the first change, barge lifts the lease (`F_SETLEASE F_UNLCK`) and marks the delegation unleased.
   - Anything else: the normal path, where the open for writing breaks the lease of any other holder.
2. **After the syscall, under the lock.**
   - The count goes down, and barge records the file's ctime as the holder's own.
   - When the count reaches 0 and the delegation is still held, barge takes the lease again.
   - If the kernel refuses (EAGAIN: someone else has the file open for writing), barge recalls the delegation. That NAS writer is the conflict.

Another client's change to a delegated file recalls the delegation and answers NFS4ERR_DELAY before it acts, as nfsd breaks delegations in `notify_change`, `vfs_rename`, `vfs_link` and `vfs_unlink`. A WRITE would get that from the lease break anyway; a RENAME, LINK or SETATTR of mode breaks no lease, and its inotify event could land inside the holder's next change and be taken for the holder's.

A recall for a change by anyone other than the holder (another client, a NAS writer, a NAS rename) holds off new delegations on that file for a while, as nfsd's `block_delegations` does. Without it a client that keeps reopening the file gets a fresh delegation each time, and another client's RENAME or REMOVE, answered NFS4ERR_DELAY until the file has none, waits for as long as that goes on. A small ring of recently recalled handles is enough: an entry pushed out early only lets a delegation through sooner.

barge also counts every client's changes in flight per file. The holder's change still answers NFS4ERR_DELAY while another client's change runs, as a guard for a change that began before the delegation existed. OPEN grants no delegation on a file while any change to it runs, because a change that began before the grant, such as a WRITE with the bypass stateid, does not see the new lease. A full table answers NFS4ERR_DELAY.

The inotify handler and the sweep skip a delegation whose holder has a change in flight. They also skip one whose current ctime equals the ctime recorded after the holder's last change. A real change from elsewhere moves ctime, at nanosecond resolution on the NAS's ext4.

Alternatives considered:
- **Recall at once but let the holder's write through, without DELAY.** The holder still gets a CB_RECALL during its own write, which is the situation that hung the Mac.
- **Return the delegation server-side.** The client would keep using a stateid barge forgot: BAD_STATEID, as in run 1.
- **Grant no delegation on `._*` files.** This is Mac-specific and leaves the same problem on ordinary files.

### Name-based changes
RENAME and REMOVE look up the handles of the source and of an existing target before they act, but only when some delegation exists. LINK changes the link count, and so the ctime, of the file it links. OPEN with truncation does the same for an existing file. These run under OPEN's lock, so the helper has a variant for code that already holds it.

### Named attributes
On a `namedattr` mount the Mac stores extended attributes as named attributes, which barge keeps as user xattrs of the file. Setting or removing one changes the file's ctime, so the inotify watch sees `IN_ATTRIB`. The first `namedattr` run of the dk 1879 load showed 9 recalls of the holder's own delegation from `xattr -w`. The OPEN that creates or truncates an attribute, a named WRITE, SETATTR of an attribute's size, and REMOVE and RENAME of one run inside the helper, around the change to their base file.

## Risks / Trade-offs

- **Unguarded window.** A NAS process that opens, writes and closes the file entirely within the holder's change (one pwrite, or the fsync of a stable WRITE) is not seen: the lease is lifted, and the ctime is then recorded as the holder's. A NAS rename, unlink or mode change inside the window is taken for the holder's too. A NAS writer that overlaps the end of the change is seen. This known limit goes in docs/features.md.
- **Another client's writer waits longer.** While the holder writes, another client's WRITE gets DELAY and its recall goes out, as with a lease break today.
- **namedattr not verified end to end.** Every run of the load on a `namedattr` mount panicked the Mac's kernel in its NFS client (dk 1928), so that path is covered by the Linux-build tests only, until a macOS VM can repeat the run.
- **Linux only.** A macOS build has no delegations, and the helper does nothing there. The tests that need leases run in Linux builds only (`zig build test-build` cross-compiled for the NAS, then run there).
