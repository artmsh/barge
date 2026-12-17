# Tasks

## 1. Change kinds and the lease

- [x] 1.1 Give changeBegin a kind (data or meta); lift the lease only for data; pass the kind at every call site (WRITE, COPY, ALLOCATE, DEALLOCATE, CLONE, SETATTR, truncating OPEN, RENAME, LINK, REMOVE, named attributes)
- [x] 1.2 COMMIT checks for a regular file, opens it read-only and fsyncs, outside changeBegin
- [x] 1.3 A data change by the holder of a delegation under recall lets go of the lease for good

## 2. What counts as the holder's

- [x] 2.1 Replace the change-time record with the inode record (change time, modification time, link count, mode, owner, group), set at the grant and after each holder change; the sweep compares it too
- [x] 2.2 Recall the delegation when the holder's change leaves no name, without the hold-off

## 3. Before a recall

- [x] 3.1 REMOVE, RENAME and LINK check the directory's mode before changeBegin
- [x] 3.2 RENAME and REMOVE look up the child whenever delegations are on
- [x] 3.3 A reclaimed delegation is not granted beside a write open or a change in flight
- [x] 3.4 The changes table holds 256 entries

## 4. Tests

- [x] 4.1 Holder's COMMIT, truncating OPEN, failed WRITE and LINK keep the delegation and lease; a notification from before the grant is ignored; a NAS chmod after the holder's change recalls; the holder's REMOVE of the last name recalls without a hold-off (Linux build)
- [x] 4.2 A second holder is recalled before the holder's WRITE, which then goes ahead with the delegation kept; the holder writes back during its own recall; a full table answers DELAY; a REMOVE the directory refuses recalls nothing (Linux build)
- [x] 4.5 Holder's RENAME over its own file recalls; a meta change keeps the lease; another client's COMMIT recalls nothing; COMMIT on a read-only file and on a directory (both builds)
- [x] 4.3 A named-attribute WRITE with a special stateid is refused by the mode (both builds)
- [x] 4.4 `zig build test` on macOS, and the Linux test binary on the NAS (armv7, musl)

## 5. Docs

- [x] 5.1 docs/features.md: the holder's change window narrowed, the write-back during a recall, the `namedattr` run row pointing at dk 1932; link the delegations spec
