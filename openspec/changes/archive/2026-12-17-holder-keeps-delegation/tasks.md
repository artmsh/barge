## 1. Grant check

- [x] 1.1 OPEN grants no read delegation while any open of the file has write access, the upgraded one included (`opens.zig`)
- [x] 1.2 Tests: an upgraded write open gets no delegation; another client's write open blocks a grant

## 2. The holder's own changes

- [x] 2.1 Delegation records track the holder's changes in flight, whether the lease is lifted, and the ctime after the holder's last change; helpers for code with and without the lock (`delegations.zig`)
- [x] 2.2 WRITE, COMMIT, COPY and CLONE destinations, ALLOCATE and DEALLOCATE, and SETATTR run inside the helper; another client's change during the holder's change answers NFS4ERR_DELAY and recalls
- [x] 2.3 OPEN with truncation of an existing file, RENAME (source and existing target), REMOVE and LINK run inside the helper
- [x] 2.4 The inotify handler and the sweep skip the holder's own changes
- [x] 2.5 Tests (Linux build): a WRITE and a COMMIT from the holder send no CB_RECALL and keep the lease; a NAS-side open for writing still recalls; a NAS writer open when the holder's change ends recalls; another client's WRITE during the holder's change is DELAY
- [x] 2.7 Another client's change to a delegated file recalls and answers NFS4ERR_DELAY first, lease or not; every client's changes in flight are counted per file, and OPEN grants no delegation while any runs; test
- [x] 2.8 A recall for someone else's change holds off new delegations on the file for a while (nfsd's `block_delegations`); test: the reopening holder gets none and the other client's retry goes through
- [x] 2.6 Named-attribute changes (OPEN create or truncate, WRITE, SETATTR of size, REMOVE, RENAME) run inside the helper around their base file; test: the holder's named-attribute create and WRITE keep its delegation

## 3. Verification and docs

- [x] 3.1 `zig build test` on the Mac; `zig build test-build` for arm-linux-musleabi run on the NAS
- [x] 3.2 E2E: an isolated barge on the NAS on another port, the Mac mounted without `namedattr`, the dk 1879 load run 3 times: no process left in state U, no `openmode` or `bad_stateid`, no lease break with one client; then a NAS-side append to a delegated file still recalls
- [x] 3.3 docs/features.md: origin dk 1879 and the known limit of the holder's change window, linking the delegations spec
