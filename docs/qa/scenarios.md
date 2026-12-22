# Test scenarios

One table per spec; the spec decides the expected result, then RFC 8881 and RFC 7862. A check reads *setup: action -> expected*;
"Quoted names" are the spec's own scenarios, a bare status is an NFS4ERR_ code, and [?] marks a result the spec leaves open.

- **unit**, **linux-unit** (Linux code only): `zig build test`; `zig build test-build -Dtarget=...` makes the binary for the guest (`tools/vm/run.py`).
- **wire**: `BARGE=path python3 -m unittest discover -s tests/wire`, on the Mac and in the guest; **/vm** needs the guest, **/arm** the NAS build under `--tcg`.
- **kernel**: a Linux NFS mount, only inside the guest. **static**: scripts with stub tools, `tools/ci/test_*.py`. **manual**: by hand.
- `tools/ci/gate.sh` runs all but kernel, wire/arm and manual. Probes under `tools/` that only print, or that nothing runs, are not coverage.

*Covered by*: "a phrase" is part of one test name in src/tests.zig, wire: and ci: name Python tests, `part` says what is missing, `-` is none.
Update it in the commit that adds the test. A new requirement gets a row; an id is never reused or renumbered.

## [mount-and-exports](../../openspec/specs/mount-and-exports/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| MNT-01 | NFSv4.1 and NFSv4.2 over one TCP port; Single-tree export mode | no rpcbind or mountd, no table: mount `HOST:/Media` at `vers=4.2`, then `HOST:/` at `vers=4.1` -> each shows exactly its directory, /proc/mounts names the version, barge has one listening socket; `HOST:/absent` -> ENOENT | kernel | - |
| MNT-02 | NFSv4.1 and NFSv4.2 over one TCP port | Mac: `mount_nfs -o vers=4.1`, with and without `namedattr`; on the latter `xattr -w`, `-l`, `-d` -> the NAS file has, then loses, the `user.` xattr | manual: only in a macOS VM (dk 1928, 1932) | - |
| MNT-03 | NFSv4.1 and NFSv4.2 over one TCP port | no arguments -> 20490, `.`, read-only, lease_time 90; port 20591 -> only there; `65536`, `x` -> non-zero exit, no listener | wire/vm | - |
| MNT-05 | NFSv4.1 and NFSv4.2 over one TCP port; NFSv4.0 is refused | one connection: program version 3 -> PROG_MISMATCH 4..4; program 100005 -> PROG_UNAVAIL; minor 0 and 3 -> MINOR_VERS_MISMATCH with no results; then minor 1 and 2 are served | wire | part: wire:test_rpc; lacks the 4..4 range, minor 3 and the empty result list |
| MNT-07 | Client owners up to 1024 bytes | 151 and 1024 bytes -> client id, 1025 -> error; two 1024-byte owners differing in the last byte -> two client ids | unit | part: "NFS4_OPAQUE_LIMIT"; lacks the two owners |
| MNT-09 | Exports-table mode | BARGE_EXPORTS {unset, empty, `0`, path, missing path} x default file {present, absent}; as a process, a missing named file and a relative export path -> non-zero exit, no listener | wire | part: "BARGE_EXPORTS startup" has the table; lacks the process and the relative path |
| MNT-10 | Exports-table mode | exports T/a and T/b/c under BARGE_DIR=T (also `T/`) -> `/a`, `/b/c`; add one outside T, or in sibling T-x -> all at full host paths | unit | part: "pseudo-root READDIR"; lacks every path outside T |
| MNT-12 | Exports-table mode; Host-specific visibility of the pseudo-root | table exports T itself and T/sub -> PUTROOTFH is the export T (fsid not 0, real entries), T/sub nested in it | unit | - |
| MNT-13 | Pseudo-root browsing; Host-specific visibility of the pseudo-root | all eight operations on `/` and on an intermediate node; READDIR one entry a page -> each name once; an export, and a node leading only to exports, closed to the host -> absent, LOOKUP ACCESS; unknown name in LOOKUP, SECINFO -> NOENT | unit | part: "pseudo-root READDIR"; lacks paging, unknown names and a hidden export directly under `/` |
| MNT-14 | Nested exports | `/Media` rw, `/Media/a/icloud` ro for A, closed to B: A crosses from `/Media/a`, CREATE there ROFS, LOOKUPP -> `/Media/a`; B -> ACCESS at the crossing, the rest of Media served | wire | part: "pseudo-root READDIR", "LOCKT enforces"; lacks the rules after the crossing, B's LOOKUP and an intermediate directory |
| MNT-15 | Nested exports; Host-specific visibility of the pseudo-root | `/Media` admits only A, `/Media/icloud` admits B: B reaches icloud from `/` and nothing else in Media [?] | wire | - |
| MNT-16 | Per-export filesystem identity | three exports of one filesystem, one nested: fsids differ from each other and from the pseudo-root's, a subdirectory keeps its export's, all kept over a restart; READDIR of the parent -> nested root has its own fsid and mounted_on_fileid != fileid, a plain directory has them equal | wire | part: "pseudo-root READDIR"; only for children of `/` |
| MNT-19 | Pseudo-root browsing; Nested exports | table with ext4, btrfs and nested exports, mount `/` at 4.2: `ls -lR`, `stat -c %d` differs per export, `df` per share, write in the rw one, EROFS in the ro one, clean umount | kernel | - |

## [directory-listing](../../openspec/specs/directory-listing/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| DIR-01 | Stable READDIR cookies | 3,000 entries on ext4 and on btrfs, pages of 1 entry and of 4 KiB: before each resume remove all entries listed so far, and once restart barge -> every other entry once, last page eof; twin: create entries between pages -> no old entry skipped or repeated | wire/vm | part: wire:test_readdir; nothing changes between its pages |
| DIR-03 | Stable READDIR cookies | `rm -rf` of 5,000 files on a 4.2 mount while a second mount lists them -> exit 0, directory gone, no error in the lister | kernel | - |
| DIR-04 | Unreadable entries reported, not dropped | directory with files, a nested export closed to the host, and a mounted proc (no file handles): with rdattr_error -> every name, the bad two with that attribute alone; without -> READDIR fails, no entries | wire/vm | - |
| DIR-06 | Unreadable entries reported, not dropped | names created and unlinked by a thread while a client pages the directory 1,000 times -> always OK, no rdattr_error but 0, untouched names always there | wire | - |
| DIR-07 | No limit on path length | 200-byte directory names to paths past 1,024 and 4,096 bytes: READDIR with filehandle, PUTFH, LOOKUP, LOOKUPP, OPEN create, SETATTR, REMOVE work; handle length as at the root | wire/vm | - |
| DIR-08 | No limit on path length | names of 255 and 256 bytes in LOOKUP, OPEN, CREATE, REMOVE, RENAME (both), LINK, and in LOOKUP and OPEN at the pseudo-root -> only 256 is NAMETOOLONG, nothing created | wire | - |

## [file-attributes](../../openspec/specs/file-attributes/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| ATT-01 | GETATTR answers only supported attributes; Settable time attributes are advertised | every bit of 0..95 and a fourth bitmap word on a file, directory, symlink, named attribute and pseudo-root -> bitmap = asked AND supported_attrs less the write-only bits, values fill the opaque exactly; only unsupported bits -> OK, empty; supported_attrs has bits 48 and 54 | wire | part: wire:test_mount; a directory only, nothing unsupported asked |
| ATT-02 | Free-space attributes; Per-object space used | the six on ext4 (reserved blocks) and btrfs = statvfs, files_avail = files_free; space_used of an empty, 1-byte, sparse 1 GiB file and a directory = st_blocks x 512, also by READDIR | wire/vm | - |
| ATT-04 | Change attribute follows ctime | on the NAS side, a tick apart: chmod, chown, link, unlink of the other name, rename, utimes, setxattr, write -> `change` differs each time; a read -> same | wire/vm | - |
| ATT-06 | SETATTR of size, mode, owner, group and times | unsquashed root: size (0, shrink, grow with a zero tail, 2^32+1), mode, owner, group, atime, mtime (given and server time), each alone, then all -> disk matches, the others unmoved, attrset exact | wire/vm | part: wire:test_setattr, "SETATTR truncates under a write open"; lack owner, group, growth, server time and each alone |
| ATT-08 | SETATTR of size, mode, owner, group and times | times -1, 0, 2^31-1, 2^31, 2^32, 2^62 s; nsec 999999999, 10^9, 0x3ffffffe, 2^31 -> GETATTR returns what was set, or an error and nothing set (nsec > 999999999: INVAL); barge still answers | wire + wire/arm | part: wire:test_time_before_1970; one time, not on arm |
| ATT-09 | SETATTR of size, mode, owner, group and times; fileid is the inode number | 4.2 mount: `touch`, `touch -d` 1969 and 2040, `truncate`, `chmod`, `cp -a`, `rsync -aH` of a tree with hard links -> server disk matches the source, `du` counts links once | kernel | - |
| ATT-12 | hidden=false is accepted | hidden = false, alone and with mode, in SETATTR, OPEN UNCHECKED4, GUARDED4, EXCLUSIVE4_1 and CREATE -> OK; true -> ATTRNOTSUPP, nothing made or changed | unit | - |
| ATT-13 | Numeric owners without squash | `no_all_squash` rule and no squash, owner and group: own id -> OK; empty, `art@local`, `+501`, `5_01`, `-1`, `501 `, `4294967296` -> BADOWNER, file unchanged; same in OPEN and CREATE -> nothing made | wire | part: "SETATTR owner and group on a squashed export"; one `user@domain` pair, SETATTR only |

## [file-handles](../../openspec/specs/file-handles/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| FH-01 | Handles identify inodes, not paths | GETFH of a file and of `/` in table mode -> type, index (0xff for pseudo), name_to_handle_at body (macOS: inode number), tag = an independent SipHash-2-4 under barge.key | wire | - |
| FH-02 | Handles identify inodes, not paths | open a/b/f, rename a, move b, rename another file over f's name: the old handle still reads the old file under the open, LOOKUPP from b -> its new parent | wire | part: wire:test_files; one rename of the file itself |
| FH-03 | Handles identify inodes, not paths | remove a file, create others until its inode number is reused (ext4) -> old handle STALE | wire/vm | - |
| FH-04 | Handles identify inodes, not paths | second ext4 mounted at x/usb inside ext4 export x: LOOKUP usb, GETFH, PUTFH, READDIR -> usb's contents or an error, never anything outside the export [?] | wire/vm | - |
| FH-05 | Hard links share one identity; fileid is the inode number | names f and d/g of one inode: equal handles and fileid = st_ino by LOOKUP and READDIR; deny WRITE through f refuses a write open through d/g | wire | part: wire:test_readdir, wire:test_mount; fileid of single names |
| FH-07 | Unverifiable handles are stale | each byte of a plain, named-attribute and pseudo handle flipped in turn, a tag from another key and from another file, an index no longer in the table -> STALE (wrong length: BADHANDLE) | wire | part: "per-share rw/ro"; export byte and index only |
| FH-08 | Handles survive restarts | handles of a file, directory, named attribute and pseudo-directory: restart, and an export appended to the table -> accepted; restart without barge.key -> STALE | wire | part: wire:test_restart; a file, same table and key |
| FH-09 | Handles survive restarts | handle in ro export A; swap A and rw export B of the same filesystem in the table, restart -> STALE, never served under B's rules [?] | wire/vm | - |

## [access-control](../../openspec/specs/access-control/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| ACC-01 | Per-export squash | file made under rules with ids, with `all_squash` alone, with neither -> owner is those ids, 65534:65534, barge's ids; single tree under 501:1000, restarted under 1001:1000 -> new files only move; `501`, `a:b` -> startup refused | wire/vm | part: "per-share squash", "exports parser"; lack default ids on disk and single tree |
| ACC-02 | Per-export squash; Per-export host rules | 127.0.0.1 and .2 squashed to different ids create at once, many times -> each file has its host's ids; .1's (rw) session used from .2 (ro) -> ROFS; .1's handle in an export closed to .2 -> ACCESS | wire/vm | part: "per-share rw/ro"; no ids, one request at a time |
| ACC-04 | Operations run as the squashed identity | squash 501:1000, with AUTH_NONE, AUTH_SYS 0:0 and AUTH_SYS of the owner: write open of a root 0644 file, and OPEN create, CREATE, REMOVE, RENAME, LINK in a root 0755 directory -> ACCESS; REMOVE of another's file in a sticky directory -> refused; barge's own supplementary group gives nothing | wire/vm | part: "a second holder"; REMOVE only |
| ACC-05 | Operations run as the squashed identity | one-byte WRITE as squashed group member to another uid's 06775 file -> set-uid and set-gid cleared, as a write by that identity does [?] | wire/vm | - |
| ACC-06 | chmod and utimes widened for writers | other uid's file: class rw -> chmod, given and server time OK; class r -> refused, unchanged; mode with owner in one SETATTR -> PERM, attrset only what was set | wire/vm | - |
| ACC-07 | Requested owners become squashed ids | file of the squashed ids: owner, group as number and `user@domain` -> OK, ctime unmoved; file of 1002:1000: owner `4242` -> PERM, `1002` -> OK and no change [?] | wire/vm | part: "SETATTR owner and group on a squashed export"; first file only, no ctime |
| ACC-08 | Host allowlist at accept | from 127.0.0.1 to .3: BARGE_CLIENTS one host, a CIDR, unset, `0`; a table admitting .1 and .2 in different exports, then `*` -> others closed without a reply; `127.0.0.1/24` stops startup | wire/vm | part: "CLIENTS: hosts", "pseudo-root READDIR"; the match alone, no connection |
| ACC-10 | Per-export host rules | host matched by /32, /24 and `*`, rules in both orders -> narrowest decides rw and ids; no rule -> ACCESS on LOOKUP and PUTFH | unit | part: "exports parser", "per-share rw/ro"; narrowest rule always first |
| ACC-12 | Mode checked on every read path | owner, group, other class with and without the bit x LOOKUP, LOOKUPP, READDIR, OPENATTR, READ, READ_PLUS, SEEK, COPY and CLONE source, ALLOCATE, DEALLOCATE, CLONE target x anonymous, bypass, open stateid; GETATTR at mode 0 -> OK | wire/vm | part: "with SQUASH, LOOKUP"; lacks the 4.2 operations but COPY, and GETATTR |
| ACC-13 | Owner override on data operations | after the OPEN: owner chmods 0 -> READ, READ_PLUS, WRITE by open, lock and bypass OK, new OPEN and its named attributes ACCESS; group member loses w -> WRITE by open and lock OK, by bypass ACCESS; other class x only -> READ OK; READDIR of an own 0300 directory ACCESS | wire/vm | part: "NFSD_MAY_OWNER_OVERRIDE", "with SQUASH, LOOKUP", "after the last CLOSE write"; lack WRITE after the chmod |
| ACC-15 | Special stateids | another client's deny-READ open x READ, READ_PLUS, SEEK, COPY and CLONE source -> anonymous SHARE_DENIED, bypass OK | wire | part: "with SQUASH, LOOKUP"; READ only (grace: RR-15) |
| ACC-16 | Special stateids | WRITE and SETATTR of size: both special values after the last CLOSE OK, against deny WRITE SHARE_DENIED, mode read-only ACCESS; stateid of a closed open, another client, another file, a delegation -> BAD_STATEID, file unchanged | wire/vm | part: "after the last CLOSE write", "SETATTR truncates under a write open"; lack SETATTR on the read-only file and foreign stateids |

## [named-attributes](../../openspec/specs/named-attributes/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| NAM-01 | Named attributes stored as user xattrs | file and directory, ext4 and btrfs: write by OPENATTR -> `user.NAME` on disk byte for byte; `user.x` and `trusted.y` set on the NAS -> only `x` seen; REMOVE -> gone, again -> NOENT | wire/vm | part: "named attributes: OPENATTR"; a file, read back through barge |
| NAM-03 | Named attributes stored as user xattrs | 60 attributes and names of 1, 110, 200 and 250 bytes set on the NAS, small pages: each listed once (or with rdattr_error), read and removed by name; twin: those listed are removed between pages [?] | wire/vm | - |
| NAM-05 | Attribute directory typed NF4ATTRDIR | "Attribute directory type" | unit | yes: "named attributes: OPENATTR" |
| NAM-06 | VERIFY and NVERIFY | OPENATTR, LOOKUP, NVERIFY change, READ: same change -> SAME, no READ; after a WRITE -> READ runs | wire | part: "VERIFY and NVERIFY"; size of a plain file |
| NAM-07 | Attribute size limits | WRITE ending at 65536 and SETATTR size 65536 -> not FBIG, 65537 -> FBIG; ext4: 1 KiB value grown to 60 KiB, and small attributes until full -> NOSPC; old values kept | wire/vm | - |
| NAM-09 | RFC 8276 xattr operations unsupported | operations 72 to 75 with full arguments, mid-compound -> NOTSUPP under their own numbers, compound stops | unit | part: "an RFC 8276 xattr"; GETXATTR only |
| NAM-10 | Stateids for named-attribute READ and WRITE | READ, WRITE, SETATTR of size with: its open, anonymous, bypass -> OK; CLOSE's leftover, the file's own open, another attribute's or client's -> BAD_STATEID; read-only open -> OPENMODE; special values against deny WRITE, in grace, on a read-only mode -> SHARE_DENIED, GRACE, ACCESS; value kept on every error | wire | part: "named attributes: WRITE takes", "after the last CLOSE write"; lack foreign and read-only stateids, deny, grace and SETATTR |
| NAM-12 | Stateids for named-attribute READ and WRITE | attribute open, its file renamed, then unlinked -> PUTFH, READ, WRITE work until CLOSE, then STALE | wire/vm | - |

## [client-state](../../openspec/specs/client-state/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| CS-01 | Session slot reply cache | ask 1, 64, 65 slots under SLOTS 64 and 64 under SLOTS 4 -> 1, 64, 64, 4 granted; last slot OK, next BADSLOT | wire | part: wire:test_mount; SLOTS 8 only |
| CS-02 | Session slot reply cache; False retries detected | resend of a cached CREATE, also on a new connection -> same bytes, run once; without cachethis -> RETRY_UNCACHED_REP; other arguments -> SEQ_FALSE_RETRY, cache kept | wire | yes: wire:test_retry, "NFS4ERR_SEQ_FALSE_RETRY, an identical" |
| CS-04 | Session slot reply cache | cachethis with a COMPOUND result of 4096 bytes -> OK and replayable, 4100 -> REP_TOO_BIG_TO_CACHE, its resend the same bytes [?] | wire | - |
| CS-06 | Aborted compounds give their slot back | arguments cut short -> GARBAGE_ARGS; a well-formed request with the same slot and sequence id runs | wire | yes: wire:test_rpc |
| CS-07 | CREATE_SESSION replay | resend beside the live session, whose slots stay as they were, and after DESTROY_SESSION -> same bytes; older and skipped ids -> SEQ_MISORDERED | wire | part: "retried after its session was destroyed"; not beside a live session |
| CS-08 | 64 concurrent client owners; Courtesy clients yield to others | 64 live owners -> 65th RESOURCE, a known one served, all 64 sessions still answer; courtesy ones among them -> fewest opens goes first, then longest idle | wire | part: "64 live owners", "fewest opens, longest idle first"; lack the 64 sessions |
| CS-10 | Lease renewal | idle lease - 1: a SEQUENCE that runs or replays renews; BADSLOT, SEQ_MISORDERED, SEQ_FALSE_RETRY and DELAY do not | unit | part: "a client whose lease ran out is courtesy"; only one that runs |
| CS-11 | Courtesy clients | "Laptop sleeps for an hour" with an open, a lock and a delegation -> after one SEQUENCE, READ by the lock, LOCKU and DELEGRETURN OK (unanswered recall: DEL-19) | unit | part: "a client whose lease ran out is courtesy"; session and open |
| CS-12 | Courtesy release policy | idle 10 leases kept, + 1 s released (BADSESSION); kept without limit with only an open, only a delegation; released with only a revoked one [?] | unit | part: "holding nothing is released after ten leases"; no delegation |
| CS-14 | Courtesy clients yield to others | LOCK, LOCKT, OPEN against a courtesy holder's lock or deny -> OK, its next SEQUENCE BADSESSION; a live holder -> DENIED, DENIED, SHARE_DENIED; a full open, lock or range table releases the longest idle that holds a slot, not one idle longer without | unit | part: "a courtesy client gives way", "a full open, lock or range table"; lack LOCKT and the idler without a slot |
| CS-16 | Courtesy release policy | A holds only a delegation, live or courtesy; B's OPEN with deny READ, retried -> granted within a lease and a sweep [?] | wire/vm | - |
| CS-17 | Session ids are unguessable | client id + 8 bytes that differ between sessions; "Guessing a session" | unit | yes: "a session id is" |
| CS-18 | Open upgrade | same owner opens READ, then WRITE -> same `other`, seqid 2, both I/Os OK by it; one CLOSE ends it; another owner or file has its own open | wire | part: "same owner shares the slot"; same access twice |
| CS-19 | DESTROY_CLIENTID refuses while busy | a session; no session but an open; no session but a delegation -> CLIENTID_BUSY; nothing -> OK | wire/vm | part: wire:test_mount; the session |
| CS-20 | Open table capacity | 1,024 OPENs of distinct files from a soft `ulimit -n` of 1024 -> all readable; one more -> error, OK after a CLOSE | wire/vm | part: "a full open, lock or range table"; no descriptors |
| CS-21 | Files removed while open | "rm while reading", "After the last close"; holder released -> descriptor closed, STALE | linux-unit | yes: "unlinked open file holds", "unlinked open file releases" |
| CS-22 | Files removed while open | unlinked and open under all_squash: WRITE, SETATTR, OPEN_DOWNGRADE, LOCKU OK; the first of two holders' CLOSE changes nothing; delegated, open closed, then unlinked: PUTFH, READ by the delegation, DELEGRETURN OK, then STALE | wire/vm | part: "two opens of one inode"; reference counts only |
| CS-25 | Files removed while open | process on a mount with dirty pages; `rm` on the server -> its read, write, fsync, close OK, no ESTALE | kernel | - |

## [locking](../../openspec/specs/locking/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| LK-01 | Byte-range lock operations | two clients: R/R OK, other pairs DENIED, neighbours OK; LOCK and LOCKT denials carry the holder's offset, length, type, owner; length 0 or past 2^64-1 INVAL, all-ones past EOF; LOCKU of the middle, and W relocked as R, free exactly that | wire | part: wire:test_lock_conflict; one W/R pair, LOCKT by status |
| LK-04 | Byte-range lock operations | OPEN_DOWNGRADE from RW/deny WRITE to R/deny NONE -> seqid + 1, WRITE OPENMODE, another client's write OPEN OK; to bits not held -> INVAL | wire | part: wire:test_operations; OPENMODE |
| LK-05 | Byte-range lock operations | TEST_STATEID current, old, made-up -> OK, OLD_STATEID, BAD_STATEID; FREE_STATEID and CLOSE with a range held -> LOCKS_HELD | unit | yes: "a write lock refuses another owner" |
| LK-07 | POSIX locking advertised; Locks order NFS clients only | `fcntl(F_SETLK)` on 4.1 and 4.2 mounts -> OK, seen by a wire client's LOCKT; `F_SETLKW` against that client returns after its LOCKU | kernel | part: "OPEN with create applies the mode"; the flag |
| LK-08 | Lock stateids accepted for I/O | READ, WRITE, COPY (each side) by lock stateid; under a read-only open WRITE and COPY target -> OPENMODE | wire | part: "go to the open it was made under"; no COPY, no OPENMODE |
| LK-10 | Locks order NFS clients only | a server process's fcntl lock and an NFS lock on one range do not see each other; a conflicting WRITEW_LT -> DENIED at once | wire | - |
| LK-11 | New locks wait for grace | grace running or over x RECLAIM_COMPLETE sent or not: new LOCK OK only when over and sent, GRACE otherwise, also for an existing lock owner | unit | part: wire:test_restart; RECLAIM_COMPLETE sent |

## [restart-recovery](../../openspec/specs/restart-recovery/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| RR-01 | Persistent server key | start in an empty directory under umask 000, take a deny-READ open -> `barge.key` (16 bytes, 0600), `barge.clients/`, `barge.deny` there and nothing in the export; second start keeps the key | wire | - |
| RR-02 | Immediate rebind | kill -9 with a client connected, start -> listens at once; a second instance on that port and directory -> non-zero exit, first still answers, state files unchanged | wire | - |
| RR-03 | Client records | EXCHANGE_ID, CREATE_SESSION, RECLAIM_COMPLETE, an anonymous READ and a refused OPEN write none; first OPEN writes one, md5(owner), also for 1024 bytes; strace: temporary file, fsync, rename, directory fsync, then the reply | wire/vm | part: "recovery records are lazy"; the record function alone |
| RR-05 | Client records | "Record write fails" at the write, the fsync and the directory fsync -> SERVERFAULT, no state; next OPEN OK | unit | yes: "record write, file sync" |
| RR-06 | Grace period only when needed | no records, with and without a stale `barge.deny` -> LOCK and deny-READ OPEN OK at once; one record, LEASE 3, `barge.deny` 9 -> GRACE until 9 s | wire | - |
| RR-07 | Grace period only when needed | records A and B: RECLAIM_COMPLETE from A twice, from B with one_fs, from unrecorded C -> still grace; B's global one ends it | wire | part: wire:test_restart; one global one each |
| RR-08 | Reclaim only by recorded clients | CLAIM_PREVIOUS: recorded, in grace OK, after its RECLAIM_COMPLETE or after grace NO_GRACE; unrecorded RECLAIM_BAD; CLAIM_DELEGATE_PREV -> NOTSUPP, also before RECLAIM_COMPLETE | wire | part: wire:test_restart; lacks after grace and CLAIM_DELEGATE_PREV |
| RR-10 | Unfinished reclaimers purged after grace | A never returns, B reclaims and renews without RECLAIM_COMPLETE, C completes -> a sweep after grace A's and B's records are gone, B BADSESSION and its deny lifted, C untouched; next restart B -> RECLAIM_BAD | wire | part: "grace purge"; lacks A and the next restart |
| RR-11 | Reclaimed delegations are granted already recalled; Read delegations for read opens | "File rewritten during the outage" -> recall flag, DELEGRETURN OK, new bytes; never returned -> DELEG_REVOKED a lease and a sweep later; "Reclaim beside a writer" -> no delegation | wire/vm | - |
| RR-12 | Reclaimed delegations are granted already recalled | open, lock and delegation stateids and client id of the last boot, also when the restart falls in the same clock second or the clock was set back to it -> BAD_STATEID, never another client's state | wire/vm | part: "a stateid from another boot"; an open, another boot id |
| RR-14 | New state waits for the client's reclaim; OPEN create modes | OPEN with create before RECLAIM_COMPLETE, or refused by grace -> GRACE, no file (LOCK: LK-11) | unit | yes: "OPEN with create checks grace" |
| RR-15 | Only deny-read opens wait for grace; Special stateids | in grace, RECLAIM_COMPLETE sent: deny NONE, WRITE OK, READ, BOTH GRACE, special I/O OK; with a real `barge.deny` left behind: every OPEN, anonymous READ, special WRITE GRACE, bypass READ OK | wire | part: "OPEN with create checks grace", "after the last CLOSE write"; flag set by hand, no OPEN that succeeds |
| RR-16 | Only deny-read opens wait for grace | first deny-READ OPEN -> `barge.deny` holds LEASE; kept while grace runs; gone a sweep after CLOSE or downgrade; one reclaimed under a longer LEASE -> rewritten to that | wire | - |
| RR-18 | Restart announced to clients | flag 0x100: recorded Linux and `apple.com` owners, through RECLAIM_COMPLETE's own compound; not an unrecorded owner, nor after grace | wire | part: wire:test_restart, "SEQUENCE announces restart"; no Mac, no unrecorded owner |
| RR-19 | Reclaim only by recorded clients; Write verifier moves on failure | mount with a file read, one with unstable writes and one locked; kill -9, restart -> no EIO, lock held, md5 right after fsync | kernel | - |

## [delegations](../../openspec/specs/delegations/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| DEL-01 | Read delegations for read opens | read open: yes; no back channel, write or read-write open, upgrade of a write open, another client's writer: no; after that writer's CLOSE: yes; DELEGATIONS 0: never, and RENAME is not DELAY | wire/vm | part: "no read delegation beside", wire:test_delegation; lack no back channel, the closed writer and DELEGATIONS 0 |
| DEL-04 | Local writes recall delegations; Revocation after an unanswered lease | LEASE 3; on the server open for write, `>>`, truncate(2) -> CB_RECALL while the writer is blocked, which goes on at DELEGRETURN or, if none comes, a lease and a sweep later; open for read -> nothing | wire/vm | part: "revoking a non-Apple"; no writer |
| DEL-05 | Local writes recall delegations | "NAS writer during the holder's write"; "... holder's rename": non-blocking write open inside a RENAME -> EWOULDBLOCK and a recall | linux-unit | part: "the holder's own WRITE", "the holder's COMMIT"; the lease stays, no writer tries it |
| DEL-07 | Rename and unlink recall delegations; Watching costs scale with delegations, not directory size | LEASE 30, folder of 4,000: rename over, rename, unlink, link, chmod, chown, touch of the delegated file -> CB_RECALL in 1 s; 500 other files changed -> no recall, one inotify watch | wire/vm | - |
| DEL-08 | Rename and unlink recall delegations | "Lost notification" (strace fakes `inotify_add_watch`): chmod -> recalled in 1 s at LEASE 2 and 5, 10 s at LEASE 90 | wire/vm | - |
| DEL-09 | Rename and unlink recall delegations | each of the six recorded fields altered alone -> sweep recalls; an event from before the grant or inside the holder's change -> kept | linux-unit | part: "the holder's COMMIT"; mode only, no event inside a change |
| DEL-12 | Callback security and versioning | CB_COMPOUND: AUTH_SYS, minor 1 and 2 as the session | unit | part: "CREATE_SESSION minorversion"; lacks the flavor |
| DEL-13 | Callback security and versioning; Single back channel per session; Back channel follows the connection; Change attribute follows ctime | 4.1, 4.2 and `nconnect=4` mounts with a delegation: server appends, chmods, renames over, removes -> each done in 2 s, the next access shows it; again after a TCP reset, clean umount | kernel | - |
| DEL-15 | Revocation after an unanswered lease | a parked revoked delegation blocks neither a deny-READ open nor a new grant | linux-unit | yes: "a parked revoked" |
| DEL-16 | Revoked delegations are reported | "Client purges after revocation"; DELEGRETURN frees too; DELEG_REVOKED on every listed use; dropped after 10 leases, flag clear | unit | part: "revoking a non-Apple", "a revoked delegation stateid answers", "parked revoked delegation is dropped"; lack the CLONE source |
| DEL-19 | Revocation keeps courtesy state; Courtesy clients | courtesy client, recall unanswered for a lease -> revoked; opens and session revive | unit | yes: "revoking a courtesy client" |
| DEL-20 | Stale-session recall rejections free immediately | BADHANDLE or BAD_STATEID after the OPEN's slot moved on -> freed a lease later, not moved -> parked; BADHANDLE with no links left -> freed at once, not so BAD_STATEID or one link | unit | part: "rejected with BADHANDLE"; lacks the link count |
| DEL-22 | Back channel follows the connection | connection closed, or CB_RECALL write fails -> CB_PATH_DOWN until the bind; not for a session that never asked | unit | yes: "a lost backchannel", "CB_RECALL write failure", wire:test_back_channel |
| DEL-25 | Pending recalls resume after BIND_CONN_TO_SESSION | LEASE 3: "Recall after rebind" -> sent 20 to 200 ms after the bind; a bind at 2 s does not extend the lease | wire/vm | part: wire:test_back_channel, "a recall that lost its connection"; no times |
| DEL-26 | Pending recalls resume after BIND_CONN_TO_SESSION | recall pending, client makes a new session with a back channel instead -> recall sent on it [?] | wire/vm | - |
| DEL-27 | Callback DELAY is retried | seven DELAYs -> waits 100, 200, 400, 800, 1600, 2000, 2000 ms; sequence id reused only as the spec lists; an answer resets the wait | unit | part: "a CB_RECALL answered"; up to 200 ms |
| DEL-28 | Macs never get back-channel status flags | "Mac loses its connection"; revoked one kept past 10 leases until DELEGRETURN, FREE_STATEID or client release | unit | part: "a recall that lost its connection", "apple.com keeps", wire:test_back_channel; lack FREE_STATEID |
| DEL-30 | Single back channel per session | bind connection 1, then 2 -> recalls on 2 only; 1 closes -> nothing; 2 closes -> CB_PATH_DOWN, nothing on 1 | wire/vm | - |
| DEL-32 | The holder's own changes keep its delegation | WRITE, SETATTR (mode, size, mtime), COPY, CLONE (/btrfs), ALLOCATE, DEALLOCATE, truncating OPEN, RENAME, LINK, REMOVE of one of two names -> no CB_RECALL, lease back; "Holder removes its delegated file" -> recalled | linux-unit | part: "the holder's own WRITE", "the holder's COMMIT"; lack size, mtime, COPY, CLONE, ALLOCATE, DEALLOCATE and the second name |
| DEL-35 | The holder's named-attribute changes keep its delegation | holder's create, WRITE, truncating OPEN, SETATTR of size, REMOVE, RENAME of a named attribute -> kept; another client's meanwhile -> DELAY and recalled | linux-unit | part: "the holder's own WRITE"; create and WRITE by the holder |
| DEL-36 | Another client's change recalls first | B: RENAME, LINK, REMOVE, SETATTR of mode and of size, WRITE, COPY, CLONE, ALLOCATE, truncating OPEN, named-attribute WRITE -> DELAY, one CB_RECALL to A, file unchanged; OK after DELEGRETURN; "Two holders" | wire/vm | part: wire:test_delegation, wire:test_back_channel, "a second holder"; WRITE, REMOVE and two holders |
| DEL-38 | Another client's change recalls first | "A reader that keeps reopening", 10 opens/s -> B's REMOVE succeeds; A gets a delegation again 60 s later (docs/features.md); none while any client's change runs | wire/vm | part: "the holder's own WRITE"; lacks the end of the hold-off |
| DEL-39 | Another client's change recalls first; Hard links share one identity | delegated through one name; B's SETATTR of mode through a second hard link, and through one in a nested export -> DELAY and a recall in both | wire/vm | - |
| DEL-41 | Only real changes recall | COMMIT by anyone -> OK; B without write on the directory: REMOVE, RENAME out and in, LINK -> ACCESS; a file as the directory -> NOTDIR; under a ro rule -> ROFS; A's delegation held throughout | linux-unit | part: "a second holder"; COMMIT, REMOVE, NOTDIR |
| DEL-42 | The holder writes back during its recall | "Holder flushes during the recall"; its lease is let go from the first write | linux-unit | yes: "a second holder" |

## [read-path](../../openspec/specs/read-path/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| RP-01 | Grant the client's transfer sizes | ask 64 KiB, 1 MiB + 4 KiB, 4 MiB -> granted 65536, 1052672, 1052672; maxread 1048576 in each; READ count 2^20 + 1 and 2^32-1 -> 1048576 bytes, eof only at the end | wire | - |
| RP-03 | Zero-copy READ | 10-byte file, READ at 9, 10, 11, 2^63-1, 2^63, 2^64-1, last in the compound and before a GETFH -> 1 then 0 bytes, eof; barge still answers | wire + wire/arm | - |
| RP-04 | Zero-copy READ; No Nagle delay | strace: READ last and uncached -> `sendfile`, no `pread`; before a GETFH, or cached -> no `sendfile`; same bytes and padding for lengths 0, 1, 3, 4, 1 MiB; TCP_NODELAY on every accepted socket | wire/vm | - |
| RP-05 | Files larger than 2 GiB | WRITE 8 KiB across 2^31 and 2^32, COMMIT, read back after a restart; SETATTR size 5 GiB, then SEEK, READ_PLUS, COPY, ALLOCATE past 4 GiB -> right offsets, no NOENT or FBIG | wire/arm | part: "asks for O_LARGEFILE"; the flag |
| RP-06 | File shrinking mid-send | client asks 1 MiB and does not read; file cut to 10 bytes; drain -> connection closed; same slot and sequence id on a new one -> OK, 10 bytes. Twin: client resets mid-send, no cut -> slot takes its next id | wire | - |
| RP-07 | Worker threads per connection | WORKERS absent, 1, 8 -> 4, 1, 8 threads per connection, gone after it; with 4, a blocked compound does not hold back another slot | wire/vm | - |
| RP-08 | Worker threads per connection | client A asks 8 READs of 1 MiB and stops reading, twin: 4 connections stop inside a record -> client B is answered in 1 s [?] | wire | - |
| RP-09 | Worker threads per connection | anonymous READ and COPY source on a FIFO, socket and device, 4 times -> error at once (READ: WRONG_TYPE), another client is still answered | wire | - |
| RP-11 | Large compounds | "63 files per compound", distinct contents; 256 operations run, 257 -> TOO_MANY_OPS and nothing runs; second file missing -> stops with NOENT, first file's data kept | wire | part: "more operations than"; a grant of 3 |
| RP-12 | Current stateid | OPEN, READ, CLOSE in one compound; after PUTFH, LOOKUP, CLOSE or with none set -> BAD_STATEID; SAVEFH ... RESTOREFH brings it back | wire | part: "named attributes: WRITE takes", wire:test_operations; on named attributes, not the resets |
| RP-13 | Oversized reply cut at the overflowing operation | "Batch too big"; overflow by READ, READDIR, GETATTR, and by an operation that finds under 8 bytes left; cachethis -> REP_TOO_BIG_TO_CACHE, replayed; connection and slot stay usable | wire | - |
| RP-14 | Grant the client's transfer sizes; Oversized reply cut at the overflowing operation | READ 1,000,000 bytes, then a last READ of 1 MiB; and one 1 MiB READ on a 64 KiB session -> the reply never exceeds the session's ca_maxresponsesize [?] | wire | - |

## [write-path](../../openspec/specs/write-path/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| WP-01 | Writes need a writable export | every mutating operation of the spec, COMMIT, OPEN for write and create, named-attribute create, WRITE, SETATTR, REMOVE: with WRITABLE 0 and an `ro` rule -> ROFS, tree unchanged; `rw` turned `ro` over a restart -> reclaim for write and bypass WRITE ROFS, read opens reclaim | wire | part: "CREATE makes directories and symlinks", "per-share rw/ro", "READ_PLUS encodes", "cross-export RENAME", wire:test_exports; CREATE, ALLOCATE, COPY, CLONE |
| WP-03 | Cross-export rename and link refused | sibling exports, and an export and its nested one, both directions -> XDEV, both sides unchanged | wire | part: "cross-export RENAME"; siblings, one way |
| WP-04 | Stable writes are durable on reply; Unstable writes start writeback | strace, aarch64 and arm: DATA_SYNC4, FILE_SYNC4 -> fsync before the reply, committed FILE_SYNC4; UNSTABLE4 at 0 and past 4 GiB -> sync_file_range of exactly that range, no fsync; COMMIT of part of the file -> fsync | wire/vm + wire/arm | part: "UNSTABLE WRITE starts", "startWriteback invokes"; lack DATA_SYNC4 and the range WRITE passes |
| WP-06 | Storage errors are mapped | 16 MiB filesystem: WRITE, FILE_SYNC4 WRITE, COPY until full -> NOSPC, verifier moved; space freed, same open -> OK; WRITE at 2^44 on ext4 -> FBIG | wire/vm | part: "a full disk, a quota"; injected errors, COPY on macOS only |
| WP-07 | Storage errors are mapped; SETATTR of size, mode, owner, group and times; Attribute size limits | offsets and sizes 2^63-1, 2^63, 2^64-1 in WRITE, SETATTR size, COPY (each side), CLONE, ALLOCATE, DEALLOCATE, SEEK, READ_PLUS, named-attribute WRITE and SETATTR -> a status (writes: FBIG or INVAL), nothing written, the same process answers | wire + wire/arm | - |
| WP-08 | Write verifier moves on failure | failed COMMIT -> low half moves, boot half stays; success, DELAY, STALE -> unmoved; restart -> boot half moves | wire/vm | part: "a full disk, a quota"; lacks DELAY, STALE and the restart |
| WP-10 | OPEN create modes | GUARDED4 new -> made, existing -> EXIST; UNCHECKED4 on an existing file -> content and mode kept, with size 0 -> cut and in attrset | wire | part: wire:test_files, "OPEN with create applies the mode"; lacks an existing file without size |
| WP-11 | OPEN create modes | A has the file open for both with deny WRITE (so no delegation); B: OPEN UNCHECKED4 with size 0 -> SHARE_DENIED, content intact | wire | - |
| WP-12 | OPEN create modes | EXCLUSIVE4_1 and EXCLUSIVE4 retried on a new session and after a restart -> same file; other verifier, size or times -> EXIST; also squashed with mode 0444 | unit | yes: "EXCLUSIVE4_1 and EXCLUSIVE4 store", "EXCLUSIVE4_1 under all_squash" |
| WP-14 | OPEN create modes | 4.1 and 4.2: `O_CREAT\|O_EXCL` new -> file, again -> EEXIST; two mounts race for a name 200 times -> one winner each | kernel | - |
| WP-15 | Client-supplied modes are not masked | barge under umask 077: OPEN create, EXCLUSIVE4_1, CREATE with 0, 0644, 0666, 0777 -> that on disk, squashed or not; directories 02775, 01777 -> on disk, or mode not in attrset [?] | wire/vm | part: "OPEN with create applies the mode", "CREATE makes directories and symlinks"; under the runner's umask |
| WP-16 | CREATE makes directories and symlinks | NF4DIR with a mode, NF4LNK dangling -> made and current; REG, BLK, CHR, SOCK, FIFO, type 99 -> BADTYPE, nothing made; existing name -> EXIST | wire | part: "CREATE makes directories and symlinks"; lacks BADTYPE and EXIST |

## [nfsv42-extras](../../openspec/specs/nfsv42-extras/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| NX-01 | Server-side COPY | 9 MiB source on ext4, target on ext4 and on btrfs at an offset: count 0, 4 MiB - 1, 4 MiB + 1 -> 4 MiB, 4 MiB - 1, 4 MiB, a loop gives the same bytes; UNSTABLE4, verifier of the next COMMIT; source offset or offset + count past EOF -> INVAL (RFC 7862 15.2.3) [?] | wire/vm | part: wire:test_operations; 64 KiB on one filesystem |
| NX-02 | Server-side COPY; ALLOCATE and DEALLOCATE | "cp of a 128 MiB file" at 4.2 -> cmp equal, 32 COPYs in the log, no READ or WRITE; `fallocate -p` -> zeros on a second mount, blocks freed; at 4.1 cp -> WRITEs, same bytes | kernel | - |
| NX-04 | Server-side COPY | source `ro` -> OK, host not admitted or mode closed -> ACCESS; target `ro` -> ROFS | unit | yes: "cross-export RENAME", "with SQUASH, LOOKUP" |
| NX-05 | Server-side COPY | target stateid of a read open -> OPENMODE, another client's -> BAD_STATEID; source unlinked but open -> OK; retry of a cached COPY -> written once | wire/vm | - |
| NX-06 | SEEK | hole, data, hole, data: DATA and HOLE from 0, inside each run, at size - 1 -> the boundary; no more data -> eof; past size -> NXIO; wholly sparse and empty files | wire/vm | part: "READ_PLUS encodes"; NXIO |
| NX-07 | ALLOCATE and DEALLOCATE | ALLOCATE past EOF -> size and blocks grow, old bytes kept; full disk -> NOSPC; length 0 -> INVAL; read open -> OPENMODE; DEALLOCATE unaligned, and past EOF -> only that range zero, blocks fall, size same | wire/vm | part: wire:test_operations; the status |
| NX-09 | READ_PLUS | offsets in data, on the edge, in a hole, in a trailing hole, at EOF -> one segment, clipped at the edge and at count, eof only at size; a loop rebuilds the file; 64 KiB session -> reply within it | wire/vm | part: "READ_PLUS encodes", wire:test_operations; DATA to EOF, one hole |
| NX-10 | CLONE where reflink exists | btrfs -> OK, a later write to the clone leaves the source; ext4 -> NOTSUPP; across -> XDEV; one 4 KiB block; source range past EOF -> INVAL | wire/vm | part: "cross-export RENAME"; ROFS only |

## [nas-service](../../openspec/specs/nas-service/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| SV-01 | OpenRC service | init script through the release symlink with a decoy conf.d beside it -> `/etc/conf.d/barge` applies; needs net and localmount; BARGE_DIR absent or table unreadable -> start_pre fails | static | part: ci:test_init_script_reads_conf_d_itself; lacks symlink, depend and start_pre |
| SV-02 | OpenRC service | after a NAS reboot the service runs from the `default` runlevel | manual | - |
| SV-03 | Settings passed as arguments; State and log locations | all 11 settings non-default -> argument n is setting n and barge's start line shows them; defaults as in the spec; BARGE_EXPORTS empty, `0`, path -> unset, 0, exported; directory BARGE_STATE or /var/lib/barge, log /var/log/barge.log | wire | part: ci:test_init_script_reads_conf_d_itself; lacks 9 of the positions, barge itself, directory and log |
| SV-06 | Per-operation log toggled at runtime | LOG 0: no COMPOUND line; USR1 -> lines; USR1 -> none; same pid, open still valid, no grace; also with DELEGATIONS 0 and under load | wire/vm | - |
| SV-07 | File-descriptor limit raised at start | soft 1024 of hard 4096 -> 4096 in /proc/PID/limits and in the log line with the table sizes; hard 1024 -> starts and logs it; soft above the budget -> unchanged | wire/vm | - |
| SV-08 | Cutover without hanging clients | stub ssh, umount, sudo, git -> order: asus consumers, asus umounts, Mac umounts, nfsd stop, port check, barge enable and start, remounts at 4; an umount fails -> nfsd not stopped; port busy -> barge neither enabled nor started; rollback steps present | static | - |

## [delivery](../../openspec/specs/delivery/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| DL-01 | CI gates on tests | `check.sh` with stub tools: Zig 0.17.0, red fmt, red unit test, red installer test, one at a time -> non-zero exit, no NAS artifact; all green -> one | static | - |
| DL-02 | CI gates on tests | scratch repository with the hooks: commit, merge, rebase, reset of main -> one run of the newest commit each; a branch commit -> none; a move during a run -> a second run | static | - |
| DL-03 | CI gates on tests; Resilient install | a push and a pull request run the checks and a build, and hold no install step or SSH key [?] | static | - |
| DL-04 | Cross-build with provenance | `artifact.py` on the built binary -> commit, SHA-256 of the file, 0.17.1, arm-linux-musleabi, generic+v7a, and a 32-bit ARM ELF; once promoted `barge` and `barge.json` are one release | static | part: ci:test_wrong_sha_checksum_toolchain_or_target_never_deploys; the refusal |
| DL-05 | Immutable, ordered releases | older sequence, same sequence with another SHA, bad checksum, retry, rollback -> `current`, `previous`, high-water mark, config and key as specified | static | yes: ci:test_atomic_release_rejects_bad_upload_and_stale_run (Linux tools; skipped on the Mac) |
| DL-06 | Immutable, ordered releases | `promote.sh` killed before each `mv`, `ln`, `sync`, on a first install and an upgrade -> binary, JSON and init script always from one complete release; a rerun finishes | static | part: ci:test_atomic_release_rejects_bad_upload_and_stale_run; one point |
| DL-07 | Immutable, ordered releases | promotions n and n + 1 at once, 50 times -> one at a time, `current` is n + 1 | static | - |
| DL-08 | Resilient install | main moves on while the checks of the older commit run -> the older is never installed, the newer is | static | - |
| DL-09 | Resilient install | SSH refused, dropped at scp and at promotion -> fresh stage after 5, 10, 20, 40, 80 s, then failure; 10 s connect timeout; checksum or provenance error -> no retry | static | part: ci:test_retries_ssh_255_and_logs_each_attempt, ci:test_scp_failure_retries_only_when_ssh_probe_exits_255, ci:test_promote_connection_drop_retries_from_mktemp, ci:test_exhausted_retries_logs_all_attempts_and_fails, ci:test_validation_failure_does_not_retry, ci:test_provenance_error_fails_before_ssh; lack the five delays |
| DL-10 | Resilient install | connection lost after publishing -> retry says `Already installed`, exit 0; sequence not above the NAS's (manual install, lost sequence file) -> not reported as deployed [?] | static | part: ci:test_atomic_release_rejects_bad_upload_and_stale_run; promote.sh alone |
| DL-12 | Install never restarts the service | promotion with stub rc-service, rc-update, kill, pkill and the old binary running -> no stub called, process alive on the old file | static | - |
| DL-13 | Merge gate | red branch by merge, fast-forward, reset, `update-ref`, `branch -f`, `commit --no-verify` or a push to a remote's main -> refused, main unmoved, failed step named; two green branches red together -> refused; a passed tree and a rollback -> no run | static | yes: ci:test_gate.py (macOS) |
| DL-14 | What the gate checks | `gate.sh` with one tool missing or one step red at a time -> that step FAILED, the rest still run, exit 1 | static | - |
