# Design

## Context

dk 1879 made a change by a delegation's holder lift barge's kernel read lease (F_SETLEASE) for the length of the change and raise a per-delegation `own` count. A notification or sweep that came while `own > 0`, or that found the change time left by the holder's last change, was taken for the holder's. Every change through barge counted, including COMMIT. Changes in flight were tracked in a 64-entry table per (file handle, client). RENAME and REMOVE looked up the file they change only while a delegation was live. The review left the findings in dk 1931.

What breaks a lease on Linux: `open` with write access and `truncate` (`break_lease` in `do_dentry_open` and `do_truncate`). `rename`, `link`, `unlink`, `chmod`, `utimes` and `setxattr` break none; nfsd recalls delegations for those itself, from `notify_change`, `vfs_rename`, `vfs_link` and `vfs_unlink`.

## Goals / Non-Goals

**Goals:**
- Lift the lease only where barge's own open would break it.
- Tell the holder's changes from others' by more than the change time.
- Let the holder flush during its own recall.
- Recall nothing for a change that changes nothing or that the kernel would refuse.

**Non-Goals:**
- Write delegations.
- Telling apart a NAS change made inside the holder's running change (the window stays, narrower).
- A macOS end-to-end run with `namedattr` (dk 1932).

## Decisions

1. **A change says what it does.** changeBegin takes a kind: `data` (WRITE, COPY into the file, ALLOCATE, DEALLOCATE, CLONE into it, SETATTR of size, a truncating OPEN) lifts the lease, `meta` (RENAME, LINK, REMOVE, SETATTR without size, every named-attribute change, a named attribute's create) only counts as the holder's. Alternative: lift for all, as before; rejected because a NAS writer that opens during a RENAME would go unseen for no reason.

2. **COMMIT is no change.** It checks that the handle is a regular file (a FIFO opened for reading would wait for a writer), then opens it read-only and fsyncs. A read-only open breaks no lease, and fsync on any descriptor reports a writeback error no descriptor has seen yet (errseq), as the write-only one did. Alternative: keep counting it as the holder's; rejected because another client's COMMIT then recalled delegations though no data moved.

3. **The record is the inode, not the change time.** At the grant and after each of the holder's changes barge records the change time, modification time, link count, mode, owner and group. A notification or sweep is counted (no recall) only when the inode still matches. This also drops a notification queued before the grant: the grant's record already includes that change. A rename over the file or a chmod in the same change-time tick (the NAS's ext4 ticks coarsely) changes the link count or mode. A rename of the file or a `touch` in the same tick moves nothing recorded and is missed, right after the grant too, where the old code recalled on any event. Alternative: compare the inode number; it never changes for the delegated descriptor.

4. **The last name gone, the delegation goes.** When the holder's change ends with a link count of 0 (its REMOVE, or its RENAME of another file over this one), barge recalls the delegation without the 60 s hold-off: the next file of that name is a new inode, and the recall exists only to free barge's descriptor. Alternative: free it at once; rejected because the client still believes it holds it and would send a stateid barge forgot.

5. **The holder writes back during its own recall.** A `data` change by the holder of a delegation in `breaking` or `recalled` state lets go of the lease (F_UNLCK) for the rest of the recall, once the change has passed the checks that could answer DELAY. nfsd does the same: the holder's own open is let past its pending break. Before, barge's O_NONBLOCK open met barge's own lease and answered DELAY until the lease break timed out, while the client would not return the delegation before its write went through. Trade-off: a NAS writer then proceeds before DELEGRETURN. The recall is already sent and the client is flushing, so the window is the client's remaining flush.

6. **leaseBroken stays as it is.** Every open for writing barge makes runs inside a `data` change that has lifted the lease, and COMMIT no longer opens for writing, so a lease break signal can only come from someone else. Skipping it for lifted leases would hide NAS writers.

7. **Permission before recall.** REMOVE, RENAME and LINK check write and search on the directory's mode bits against the share's squash ids before changeBegin. The kernel still decides the sticky bit and ACLs; this check only keeps a client that cannot change the directory from forcing recalls. A handle that is no directory gets NFS4ERR_NOTDIR there, as nfsd's `fh_verify(S_IFDIR)` answers, so a crafted REMOVE on a delegated file cannot recall it either; one that cannot be stat'ed is left to the operation.

8. **Look up the child always.** RENAME and REMOVE look up the file they change whenever delegations are on, not only while one is live. A grant between the old check and changeBegin made the change count on the directory, a self-recall later.

9. **Reclaimed grants obey the same conditions.** A CLAIM_PREVIOUS reclaim of a delegation is granted only with no write open and no change in flight, as a new grant is.

10. **A bigger table, still bounded.** The changes table grows from 64 to 256 entries, four per client slot; each entry lives only while its operation runs (two for RENAME). A full table still answers NFS4ERR_DELAY. Alternative: track only while a delegation is live; rejected because a change that began before the grant would then be invisible to it, the race dk 1879 closed.

## Risks / Trade-offs

- [The holder's change window] A NAS process that opens, writes and closes the file entirely inside a `data` change by the holder is still unseen. Narrower than before: `meta` changes keep the lease. Recorded in docs/features.md.
- [Write-back during a recall] A NAS writer goes ahead before DELEGRETURN (decision 5). Recorded in docs/features.md.
- [Stat after each change] Each holder change ends with one fstatat on barge's descriptor; WRITEs without a delegation pay nothing extra.
- [Linux-only coverage] The delegation paths are tested by the Linux-build tests on the NAS; CI runs macOS only.
