# Test scenarios

One table per spec; the spec decides the expected result, then RFC 8881 and RFC 7862. A check reads *setup: action -> expected*;
"Quoted names" are the spec's own scenarios, a bare status is an NFS4ERR_ code, and [?] marks a result the spec leaves open.

- **unit**, **linux-unit** (Linux code only): `zig build test`; `zig build test-build -Dtarget=...` makes the binary for the guest (`tools/vm/run.py`).
- **wire**: `BARGE=path python3 tests/run.py tests/wire` (several processes; `python3 -m unittest` works too), on the Mac and in the guest; **/vm** needs the guest, **/arm** the NAS build under `--tcg`.
- **kernel**: a Linux NFS mount, only inside the guest. **static**: scripts with stub tools, `tools/ci/test_*.py`. **manual**: by hand.
- `tools/ci/gate.sh` runs all but manual. Probes under `tools/` that only print, or that nothing runs, are not coverage.

*Covered by*: "a phrase" is part of one test name in src/tests.zig, wire: and ci: name Python tests, `part` says what is missing, `-` is none.
Update it in the commit that adds the test. A new requirement gets a row; an id is never reused or renumbered.

## [mount-and-exports](../../openspec/specs/mount-and-exports/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| MNT-01 | NFSv4.1 and NFSv4.2 over one TCP port; Single-tree export mode | no rpcbind or mountd, no table: mount `HOST:/Media` at `vers=4.2`, then `HOST:/` at `vers=4.1` -> each shows exactly its directory, /proc/mounts names the version, barge has one listening socket; `HOST:/absent` -> ENOENT | kernel | yes: kernel:test_single_tree |
| MNT-02 | NFSv4.1 and NFSv4.2 over one TCP port | Mac: `mount_nfs -o vers=4.1`, with and without `namedattr`; on the latter `xattr -w`, `-l`, `-d` -> the NAS file has, then loses, the `user.` xattr | manual: only in a macOS VM (dk 1928, 1932) | - |
| MNT-03 | NFSv4.1 and NFSv4.2 over one TCP port | no arguments -> 20490, `.`, read-only, lease_time 90; port 20591 -> only there; `65536`, `x` -> non-zero exit, no listener | wire/vm | yes: wire:test_defaults, wire:test_refused_starts |
| MNT-05 | NFSv4.1 and NFSv4.2 over one TCP port; NFSv4.0 is refused | one connection: program version 3 -> PROG_MISMATCH 4..4; program 100005 -> PROG_UNAVAIL; minor 0 and 3 -> MINOR_VERS_MISMATCH with no results; then minor 1 and 2 are served | wire | yes: wire:test_versions |
| MNT-07 | Client owners up to 1024 bytes | 151 and 1024 bytes -> client id, 1025 -> error; two 1024-byte owners differing in the last byte -> two client ids | unit | yes: wire:test_client_owners, "NFS4_OPAQUE_LIMIT" |
| MNT-09 | Exports-table mode | BARGE_EXPORTS {unset, empty, `0`, path, missing path} x default file {present, absent}; as a process, a missing named file and a relative export path -> non-zero exit, no listener | wire | yes: "BARGE_EXPORTS startup", wire:test_defaults, wire:test_refused_starts |
| MNT-10 | Exports-table mode | exports T/a and T/b/c under BARGE_DIR=T (also `T/`) -> `/a`, `/b/c`; add one outside T, or in sibling T-x -> all at full host paths | unit | yes: "MNT-10" in src/tests_names.zig |
| MNT-12 | Exports-table mode; Host-specific visibility of the pseudo-root | table exports T itself and T/sub -> PUTROOTFH is the export T (fsid not 0, real entries), T/sub nested in it | unit | yes: wire:test_root_is_an_export |
| MNT-13 | Pseudo-root browsing; Host-specific visibility of the pseudo-root | all eight operations on `/` and on an intermediate node; READDIR one entry a page -> each name once; an export, and a node leading only to exports, closed to the host -> absent, LOOKUP ACCESS; unknown name in LOOKUP, SECINFO -> NOENT | unit | yes: wire:test_pseudo_root |
| MNT-14 | Nested exports | `/Media` rw, `/Media/a/icloud` ro for A, closed to B: A crosses from `/Media/a`, CREATE there ROFS, LOOKUPP -> `/Media/a`; B -> ACCESS at the crossing, the rest of Media served | wire | yes: wire:test_nested_rules |
| MNT-15 | Nested exports; Host-specific visibility of the pseudo-root | `/Media` admits only A, `/Media/icloud` admits B: B sees Media as a pseudo-directory with icloud alone in it | wire | yes: wire:test_nested_in_a_closed_export |
| MNT-16 | Per-export filesystem identity | three exports of one filesystem, one nested: fsids differ from each other and from the pseudo-root's, a subdirectory keeps its export's, all kept over a restart; READDIR of the parent -> nested root has its own fsid and mounted_on_fileid != fileid, a plain directory has them equal | wire | yes: wire:test_filesystem_ids |
| MNT-19 | Pseudo-root browsing; Nested exports | table with ext4, btrfs and nested exports, mount `/` at 4.2: `ls -lR`, `stat -c %d` differs per export, `df` per share, write in the rw one, EROFS in the ro one, clean umount | kernel | yes: kernel:test_exports_tree |
| MNT-20 | Nested exports; Host-specific visibility of the pseudo-root | `/a` open, `/a/b` closed, `/a/b/c/d` open to the host: `b` is a pseudo-directory (fsid 0) that shows only `c`, its other names NOENT, CREATE ROFS, LOOKUPP climbs back to `/`; `/` itself exported but closed -> the same from the root | wire | yes: wire:test_pseudo_directories_on_the_way |

## [directory-listing](../../openspec/specs/directory-listing/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| DIR-01 | Stable READDIR cookies | 3,000 entries on ext4 and on btrfs, pages of 1 entry and of 4 KiB: before each resume remove all entries listed so far, and once restart barge -> every other entry once, last page eof; twin: create entries between pages -> no old entry skipped or repeated | wire/vm | yes: wire:test_cookies |
| DIR-03 | Stable READDIR cookies | `rm -rf` of 5,000 files on a 4.2 mount while a second mount lists them -> exit 0, directory gone, no error in the lister | kernel | yes: kernel:test_remove_while_listing |
| DIR-04 | Unreadable entries reported, not dropped | directory with files, a nested export closed to the host, and a mounted proc (no file handles): with rdattr_error -> every name, the bad two with that attribute alone; without -> READDIR fails, no entries | wire/vm | yes: wire:test_unreadable_entries |
| DIR-06 | Unreadable entries reported, not dropped | names created and unlinked by a thread while a client pages the directory 1,000 times -> always OK, no rdattr_error but 0, untouched names always there | wire | yes: wire:test_vanishing_entries |
| DIR-07 | No limit on path length | 200-byte directory names to paths past 1,024 and 4,096 bytes: READDIR with filehandle, PUTFH, LOOKUP, LOOKUPP, OPEN create, SETATTR, REMOVE work; handle length as at the root | wire/vm | yes: wire:test_deep_paths |
| DIR-08 | No limit on path length | names of 255 and 256 bytes in LOOKUP, OPEN, CREATE, REMOVE, RENAME (both), LINK, and in LOOKUP and OPEN at the pseudo-root -> only 256 is NAMETOOLONG, nothing created | wire | yes: wire:test_name_length |

## [file-attributes](../../openspec/specs/file-attributes/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| ATT-01 | GETATTR answers only supported attributes; Settable time attributes are advertised | every bit of 0..95 and a fourth bitmap word on a file, directory, symlink, named attribute and pseudo-root -> bitmap = asked AND supported_attrs less the write-only bits, values fill the opaque exactly; only unsupported bits -> OK, empty; supported_attrs has bits 48 and 54 | wire | yes: wire:test_getattr_bitmap |
| ATT-02 | Free-space attributes; Per-object space used | the six on ext4 (reserved blocks) and btrfs = statvfs, files_avail = files_free; space_used of an empty, 1-byte, sparse 1 GiB file and a directory = st_blocks x 512, also by READDIR | wire/vm | yes: wire:test_space |
| ATT-04 | Change attribute follows ctime | on the NAS side, a tick apart: chmod, chown, link, unlink of the other name, rename, utimes, setxattr, write -> `change` differs each time; a read -> same | wire/vm | yes: wire:test_change |
| ATT-06 | SETATTR of size, mode, owner, group and times | unsquashed root: size (0, shrink, grow with a zero tail, 2^32+1), mode, owner, group, atime, mtime (given and server time), each alone, then all -> disk matches, the others unmoved, attrset exact | wire/vm | yes: wire:test_setattr_each |
| ATT-08 | SETATTR of size, mode, owner, group and times | times -1, 0, 2^31-1, 2^31, 2^32, 2^62 s; nsec 999999999, 10^9, 0x3ffffffe, 2^31 -> GETATTR returns what was set, or an error and nothing set (nsec > 999999999: INVAL); barge still answers | wire + wire/arm | yes: wire:test_time_range |
| ATT-09 | SETATTR of size, mode, owner, group and times; fileid is the inode number | 4.2 mount: `touch`, `touch -d` 1969 and 2040, `truncate`, `chmod`, `cp -a`, `rsync -aH` of a tree with hard links -> server disk matches the source, `du` counts links once | kernel | part: kernel:test_attributes; `cp -a` only, the guest has no rsync |
| ATT-12 | hidden=false is accepted | hidden = false, alone and with mode, in SETATTR, OPEN UNCHECKED4, GUARDED4, EXCLUSIVE4_1 and CREATE -> OK; true -> ATTRNOTSUPP, nothing made or changed | unit | yes: wire:test_hidden |
| ATT-13 | Numeric owners without squash | `no_all_squash` rule and no squash, owner and group: own id -> OK; empty, `art@local`, `+501`, `5_01`, `-1`, `501 `, `4294967296` -> BADOWNER, file unchanged; same in OPEN and CREATE -> nothing made | wire | yes: wire:test_owner_strings |

## [file-handles](../../openspec/specs/file-handles/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| FH-01 | Handles identify inodes, not paths | GETFH of a file and of `/` in table mode -> type, index (0xff for pseudo), name_to_handle_at body (macOS: inode number), tag = an independent SipHash-2-4 under barge.key | wire | yes: wire:test_layout |
| FH-02 | Handles identify inodes, not paths | open a/b/f, rename a, move b, rename another file over f's name: the old handle still reads the old file under the open, LOOKUPP from b -> its new parent | wire | yes: wire:test_follows_the_inode |
| FH-03 | Handles identify inodes, not paths | remove a file, create others until its inode number is reused (ext4) -> old handle STALE | wire/vm | yes: wire:test_reused_inode |
| FH-04 | Handles identify inodes, not paths | second ext4 mounted at x/usb inside ext4 export x: LOOKUP usb, GETFH, PUTFH, READDIR -> ACCESS, rdattr_error in READDIR, a handle an older barge gave out STALE; exported as well -> usb's contents | wire/vm | yes: wire:test_mounted_below |
| FH-05 | Hard links share one identity; fileid is the inode number | names f and d/g of one inode: equal handles and fileid = st_ino by LOOKUP and READDIR; deny WRITE through f refuses a write open through d/g | wire | yes: wire:test_hard_links |
| FH-07 | Unverifiable handles are stale | each byte of a plain, named-attribute and pseudo handle flipped in turn, a tag from another key and from another file, an index no longer in the table -> STALE (wrong length: BADHANDLE) | wire | yes: wire:test_unverifiable |
| FH-08 | Handles survive restarts | handles of a file, directory, named attribute and pseudo-directory: restart, and an export appended to the table -> accepted; restart without barge.key -> STALE | wire | yes: wire:test_restarts |
| FH-09 | Handles survive restarts | handle in ro export A; swap A and rw export B of the same filesystem in the table, restart -> accepted, under A's rules | wire/vm | yes: wire:test_reordered_exports |
| FH-10 | Handles stay inside their export | a file bind-mounted over one in the export: LOOKUP, OPEN, OPEN UNCHECKED4 with size 0 -> ACCESS, its bytes untouched | wire/vm | yes: wire:test_file_mounted_below |
| FH-11 | Handles stay inside their export | directory moved out of the export -> STALE; the export directory itself renamed -> its handles still work (Linux) | wire | yes: wire:test_moved_out |
| FH-12 | Handles survive restarts | four exports, the table reversed -> same handles, fsids and pseudo-directories, `barge.numbers` unmoved; two lines removed and a new path added -> theirs STALE, the new number unused before; lines back -> handles accepted; the file cut short -> startup refused | wire | yes: wire:test_export_numbers |
| FH-13 | Handles survive restarts | restart without `barge.numbers`, as after an upgrade -> handles from before accepted | wire | yes: wire:test_first_numbers |

## [access-control](../../openspec/specs/access-control/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| ACC-01 | Per-export squash | file made under rules with ids, with `all_squash` alone, with neither -> owner is those ids, 65534:65534, barge's ids; single tree under 501:1000, restarted under 1001:1000 -> new files only move; `501`, `a:b` -> startup refused | wire/vm | yes: wire:test_squash_ids, wire:test_refused_starts |
| ACC-02 | Per-export squash; Per-export host rules | 127.0.0.1 and .2 squashed to different ids create at once, many times -> each file has its host's ids; .1's (rw) session used from .2 (ro) -> ROFS; .1's handle in an export closed to .2 -> ACCESS | wire/vm | yes: wire:test_identity_follows_the_host |
| ACC-04 | Operations run as the squashed identity | squash 501:1000, with AUTH_NONE, AUTH_SYS 0:0 and AUTH_SYS of the owner: write open of a root 0644 file, and OPEN create, CREATE, REMOVE, RENAME, LINK in a root 0755 directory -> ACCESS; REMOVE of another's file in a sticky directory -> refused; barge's own supplementary group gives nothing | wire/vm | yes: wire:test_runs_as_the_squashed_identity |
| ACC-05 | Operations run as the squashed identity | one-byte WRITE as squashed group member to another uid's 06775 file -> set-uid and set-gid cleared, as a write by that identity does; so by COPY and ALLOCATE; unsquashed root's WRITE keeps them | wire/vm | yes: wire:test_write_drops_set_id_bits |
| ACC-06 | chmod and utimes widened for writers | other uid's file: class rw -> chmod, given and server time OK; class r -> refused, unchanged; mode with owner in one SETATTR -> PERM, attrset only what was set | wire/vm | yes: wire:test_chmod_and_utimes_by_a_writer |
| ACC-07 | Requested owners become squashed ids | file of the squashed ids: owner, group as number and `user@domain` -> OK, ctime unmoved; file of 1002:1000: owner `4242` -> PERM, `1002` -> OK and no change | wire/vm | yes: wire:test_requested_owners |
| ACC-08 | Host allowlist at accept | from 127.0.0.1 to .3: BARGE_CLIENTS one host, a CIDR, unset, `0`; a table admitting .1 and .2 in different exports, then `*` -> others closed without a reply; `127.0.0.1/24` stops startup | wire/vm | yes: wire:test_connecting_hosts, wire:test_refused_starts |
| ACC-10 | Per-export host rules | host matched by /32, /24 and `*`, rules in both orders -> narrowest decides rw and ids; no rule -> ACCESS on LOOKUP and PUTFH | unit | yes: "ACC-10" in src/tests_names.zig |
| ACC-12 | Mode checked on every read path | owner, group, other class with and without the bit x LOOKUP, LOOKUPP, READDIR, OPENATTR, READ, READ_PLUS, SEEK, COPY and CLONE source, ALLOCATE, DEALLOCATE, CLONE target x anonymous, bypass, open stateid; GETATTR at mode 0 -> OK | wire/vm | yes: wire:test_mode_checks |
| ACC-13 | Owner override on data operations | after the OPEN: owner chmods 0 -> READ, READ_PLUS, WRITE by open, lock and bypass OK, new OPEN and its named attributes ACCESS; group member loses w -> WRITE by open and lock OK, by bypass ACCESS; other class x only -> READ OK; READDIR of an own 0300 directory ACCESS | wire/vm | yes: wire:test_after_the_open |
| ACC-15 | Special stateids | another client's deny-READ open x READ, READ_PLUS, SEEK, COPY and CLONE source -> anonymous SHARE_DENIED, bypass OK | wire | yes: wire:test_reads_against_deny_read |
| ACC-16 | Special stateids | WRITE and SETATTR of size: both special values after the last CLOSE OK, against deny WRITE SHARE_DENIED, mode read-only ACCESS; stateid of a closed open, another client, another file, a delegation -> BAD_STATEID, file unchanged | wire/vm | yes: wire:test_writes, wire:test_special_writes_ask_the_mode |

## [named-attributes](../../openspec/specs/named-attributes/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| NAM-01 | Named attributes stored as user xattrs | file and directory, ext4 and btrfs: write by OPENATTR -> `user.NAME` on disk byte for byte; `user.x` and `trusted.y` set on the NAS -> only `x` seen; REMOVE -> gone, again -> NOENT | wire/vm | yes: wire:test_stored_as_xattrs |
| NAM-03 | Named attributes stored as user xattrs; Attribute names; Stable attribute cookies | 60 attributes and names of 1, 110, 200 and 250 bytes set on the NAS, small pages: each listed once (or with rdattr_error), read and removed by name; twin: those listed are removed between pages | wire/vm | yes: wire:test_many_and_long_names |
| NAM-05 | Attribute directory typed NF4ATTRDIR | "Attribute directory type" | unit | yes: "named attributes: OPENATTR" |
| NAM-06 | VERIFY and NVERIFY | OPENATTR, LOOKUP, NVERIFY change, READ: same change -> SAME, no READ; after a WRITE -> READ runs | wire | yes: wire:test_nverify |
| NAM-07 | Attribute size limits | WRITE ending at 65536 and SETATTR size 65536 -> not FBIG, 65537 -> FBIG; ext4: 1 KiB value grown to 60 KiB, and small attributes until full -> NOSPC; old values kept | wire/vm | yes: wire:test_size_limits, wire:test_no_space |
| NAM-09 | RFC 8276 xattr operations unsupported | operations 72 to 75 with full arguments, mid-compound -> NOTSUPP under their own numbers, compound stops | unit | yes: wire:test_rfc8276 |
| NAM-10 | Stateids for named-attribute READ and WRITE | READ, WRITE, SETATTR of size with: its open, anonymous, bypass -> OK; CLOSE's leftover, the file's own open, another attribute's or client's -> BAD_STATEID; read-only open -> OPENMODE; special values against deny WRITE, in grace, on a read-only mode -> SHARE_DENIED, GRACE, ACCESS; value kept on every error | wire | yes: wire:test_stateids, wire:test_special_writes_in_grace, wire:test_special_writes_ask_the_mode |
| NAM-12 | Stateids for named-attribute READ and WRITE | attribute open, its file renamed, then unlinked -> PUTFH, READ, WRITE work until CLOSE, then STALE | wire/vm | yes: wire:test_open_outlives_the_name |

## [client-state](../../openspec/specs/client-state/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| CS-01 | Session slot reply cache | ask 1, 64, 65 slots under SLOTS 64 and 64 under SLOTS 4 -> 1, 64, 64, 4 granted; last slot OK, next BADSLOT | wire | yes: wire:test_slots |
| CS-02 | Session slot reply cache; False retries detected | resend of a cached CREATE, also on a new connection -> same bytes, run once; without cachethis -> RETRY_UNCACHED_REP; other arguments -> SEQ_FALSE_RETRY, cache kept | wire | yes: wire:test_retry, "NFS4ERR_SEQ_FALSE_RETRY, an identical" |
| CS-26 | Session slot reply cache; False retries detected | resend of a cached CREATE on a new connection with another highest slot id -> same bytes, run once; other operations -> SEQ_FALSE_RETRY | wire | yes: wire:test_retry_with_another_highest_slot |
| CS-04 | Session slot reply cache | cachethis with a COMPOUND result of 4096 bytes -> OK and replayable, 4100 -> REP_TOO_BIG_TO_CACHE, its resend the same bytes [?] | wire | yes: wire:test_reply_cache_limit |
| CS-06 | Aborted compounds give their slot back | arguments cut short -> GARBAGE_ARGS; a well-formed request with the same slot and sequence id runs | wire | yes: wire:test_rpc |
| CS-07 | CREATE_SESSION replay | resend beside the live session, whose slots stay as they were, and after DESTROY_SESSION -> same bytes; older and skipped ids -> SEQ_MISORDERED | wire | yes: wire:test_create_session_replay |
| CS-08 | 64 concurrent client owners; Courtesy clients yield to others | 64 live owners -> 65th RESOURCE, a known one served, all 64 sessions still answer; courtesy ones among them -> fewest opens goes first, then longest idle | wire | yes: wire:test_64_owners |
| CS-10 | Lease renewal | idle lease - 1: a SEQUENCE that runs or replays renews; BADSLOT, SEQ_MISORDERED, SEQ_FALSE_RETRY and DELAY do not | unit | yes: "CS-10" in src/tests_state.zig |
| CS-11 | Courtesy clients | "Laptop sleeps for an hour" with an open, a lock and a delegation -> after one SEQUENCE, READ by the lock, LOCKU and DELEGRETURN OK (unanswered recall: DEL-19) | unit | yes: "CS-11" in src/tests_state.zig |
| CS-12 | Courtesy release policy | idle 10 leases kept, + 1 s released (BADSESSION); kept without limit with only an open, only a delegation; released with only a revoked one [?] | unit | yes: "CS-12" in src/tests_state.zig |
| CS-14 | Courtesy clients yield to others | LOCK, LOCKT, OPEN against a courtesy holder's lock or deny -> OK, its next SEQUENCE BADSESSION; a live holder -> DENIED, DENIED, SHARE_DENIED; a full open, lock or range table releases the longest idle that holds a slot, not one idle longer without | unit | yes: wire:test_courtesy_gives_way, "a full open, lock or range table", "CS-14" in src/tests_state.zig |
| CS-16 | Courtesy release policy | A holds only a delegation, live or courtesy; B's OPEN with deny READ, retried -> granted within a lease and a sweep [?] | wire/vm | yes: wire:test_deny_read_against_a_delegation |
| CS-17 | Session ids are unguessable | client id + 8 bytes that differ between sessions; "Guessing a session" | unit | yes: "a session id is" |
| CS-18 | Open upgrade | same owner opens READ, then WRITE -> same `other`, seqid 2, both I/Os OK by it; one CLOSE ends it; another owner or file has its own open | wire | yes: wire:test_upgrade |
| CS-19 | DESTROY_CLIENTID refuses while busy | a session; no session but an open; no session but a delegation -> CLIENTID_BUSY; nothing -> OK | wire/vm | yes: wire:test_destroy_clientid |
| CS-20 | Open table capacity | 1,024 OPENs of distinct files from a soft `ulimit -n` of 1024 -> all readable; one more -> error, OK after a CLOSE | wire/vm | yes: wire:test_1024_opens |
| CS-21 | Files removed while open | "rm while reading", "After the last close"; holder released -> descriptor closed, STALE | linux-unit | yes: "unlinked open file holds", "unlinked open file releases" |
| CS-22 | Files removed while open | unlinked and open under all_squash: WRITE, SETATTR, OPEN_DOWNGRADE, LOCKU OK; the first of two holders' CLOSE changes nothing; delegated, open closed, then unlinked: PUTFH, READ by the delegation, DELEGRETURN OK, then STALE | wire/vm | yes: wire:test_unlinked_while_open |
| CS-25 | Files removed while open | process on a mount with dirty pages; `rm` on the server -> its read, write, fsync, close OK, no ESTALE | kernel | yes: kernel:test_removed_on_the_server |

## [locking](../../openspec/specs/locking/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| LK-01 | Byte-range lock operations | two clients: R/R OK, other pairs DENIED, neighbours OK; LOCK and LOCKT denials carry the holder's offset, length, type, owner; length 0 or past 2^64-1 INVAL, all-ones past EOF; LOCKU of the middle, and W relocked as R, free exactly that | wire | yes: wire:test_ranges |
| LK-04 | Byte-range lock operations | OPEN_DOWNGRADE from RW/deny WRITE to R/deny NONE -> seqid + 1, WRITE OPENMODE, another client's write OPEN OK; to bits not held -> INVAL | wire | yes: wire:test_downgrade |
| LK-05 | Byte-range lock operations | TEST_STATEID current, old, made-up -> OK, OLD_STATEID, BAD_STATEID; FREE_STATEID and CLOSE with a range held -> LOCKS_HELD | unit | yes: "a write lock refuses another owner" |
| LK-07 | POSIX locking advertised; Locks order NFS clients only | `fcntl(F_SETLK)` on 4.1 and 4.2 mounts -> OK, seen by a wire client's LOCKT; `F_SETLKW` against that client returns after its LOCKU | kernel | yes: kernel:test_locks |
| LK-08 | Lock stateids accepted for I/O | READ, WRITE, COPY (each side) by lock stateid; under a read-only open WRITE and COPY target -> OPENMODE | wire | yes: wire:test_io_by_lock_stateid |
| LK-10 | Locks order NFS clients only | a server process's fcntl lock and an NFS lock on one range do not see each other; a conflicting WRITEW_LT -> DENIED at once | wire | yes: wire:test_only_between_clients |
| LK-11 | New locks wait for grace | grace running or over x RECLAIM_COMPLETE sent or not: new LOCK OK only when over and sent, GRACE otherwise, also for an existing lock owner | unit | yes: "LK-11" in src/tests_state.zig |

## [restart-recovery](../../openspec/specs/restart-recovery/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| RR-01 | Persistent server key | start in an empty directory under umask 000, take a deny-READ open -> `barge.key` (16 bytes, 0600), `barge.boot`, `barge.clients/`, `barge.deny` there and nothing in the export; second start keeps the key | wire | yes: wire:test_first_start |
| RR-02 | Immediate rebind | kill -9 with a client connected, start -> listens at once; a second instance on that port and directory -> non-zero exit, first still answers, state files unchanged | wire | yes: wire:test_state.Restart.test_rebind |
| RR-03 | Client records | EXCHANGE_ID, CREATE_SESSION, RECLAIM_COMPLETE, an anonymous READ and a refused OPEN write none; first OPEN writes one, md5(owner), also for 1024 bytes; strace: temporary file, fsync, rename, directory fsync, then the reply | wire/vm | yes: wire:test_client_records, wire:test_record_before_the_reply |
| RR-05 | Client records | "Record write fails" at the write, the fsync and the directory fsync -> SERVERFAULT, no state; next OPEN OK | unit | yes: "record write, file sync" |
| RR-06 | Grace period only when needed | no records, with and without a stale `barge.deny` -> LOCK and deny-READ OPEN OK at once; one record, LEASE 3, `barge.deny` 9 -> GRACE until 9 s | wire | yes: wire:test_grace_length |
| RR-07 | Grace period only when needed | records A and B: RECLAIM_COMPLETE from A twice, from B with one_fs, from unrecorded C -> still grace; B's global one ends it | wire | yes: wire:test_grace_ends_early |
| RR-08 | Reclaim only by recorded clients | CLAIM_PREVIOUS: recorded, in grace OK, after its RECLAIM_COMPLETE or after grace NO_GRACE; unrecorded RECLAIM_BAD; CLAIM_DELEGATE_PREV -> NOTSUPP, also before RECLAIM_COMPLETE | wire | yes: wire:test_who_may_reclaim |
| RR-10 | Unfinished reclaimers purged after grace | A never returns, B reclaims and renews without RECLAIM_COMPLETE, C completes -> a sweep after grace A's and B's records are gone, B BADSESSION and its deny lifted, C untouched; next restart B -> RECLAIM_BAD | wire | yes: wire:test_unfinished_reclaimers |
| RR-11 | Reclaimed delegations are granted already recalled; Read delegations for read opens | "File rewritten during the outage" -> recall flag, DELEGRETURN OK, new bytes; never returned -> DELEG_REVOKED a lease and a sweep later; "Reclaim beside a writer" -> no delegation | wire/vm | yes: wire:test_reclaimed_delegations |
| RR-12 | Reclaimed delegations are granted already recalled | open, lock and delegation stateids and client id of the last boot, also when the restart falls in the same clock second or the clock was set back to it -> BAD_STATEID, never another client's state | wire/vm | yes: wire:test_state_of_the_last_boot, "RR-12" in src/tests_state.zig |
| RR-14 | New state waits for the client's reclaim; OPEN create modes | OPEN with create before RECLAIM_COMPLETE, or refused by grace -> GRACE, no file (LOCK: LK-11) | unit | yes: "OPEN with create checks grace" |
| RR-15 | Only deny-read opens wait for grace; Special stateids | in grace, RECLAIM_COMPLETE sent: deny NONE, WRITE OK, READ, BOTH GRACE, special I/O OK; with a real `barge.deny` left behind: every OPEN, anonymous READ, special WRITE GRACE, bypass READ OK | wire | yes: wire:test_opens_in_grace |
| RR-16 | Only deny-read opens wait for grace | first deny-READ OPEN -> `barge.deny` holds LEASE; kept while grace runs; gone a sweep after CLOSE or downgrade; one reclaimed under a longer LEASE -> rewritten to that | wire | yes: wire:test_barge_deny |
| RR-18 | Restart announced to clients | flag 0x100: recorded Linux and `apple.com` owners, through RECLAIM_COMPLETE's own compound; not an unrecorded owner, nor after grace | wire | yes: wire:test_who_may_reclaim |
| RR-19 | Reclaim only by recorded clients; Write verifier moves on failure | mount with a file read, one with unstable writes and one locked; kill -9, restart -> no EIO, lock held, md5 right after fsync | kernel | yes: kernel:test_restart |
| RR-20 | Grace period only when needed; Reclaim only by recorded clients | the only recorded client restarts itself in grace -> CLAIM_PREVIOUS RECLAIM_BAD, its RECLAIM_COMPLETE ends the grace | wire | yes: wire:test_reboot_in_grace |

## [delegations](../../openspec/specs/delegations/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| DEL-01 | Read delegations for read opens | read open: yes; no back channel, write or read-write open, upgrade of a write open, another client's writer: no; after that writer's CLOSE: yes; DELEGATIONS 0: never, and RENAME is not DELAY | wire/vm | yes: wire:test_who_gets_one |
| DEL-04 | Local writes recall delegations; Revocation after an unanswered lease | LEASE 3; on the server open for write, `>>`, truncate(2) -> CB_RECALL while the writer is blocked, which goes on at DELEGRETURN or, if none comes, a lease and a sweep later; open for read -> nothing | wire/vm | yes: wire:test_local_writer, wire:test_recall_after_an_unanswered_one, "DEL-04" in src/tests_state.zig |
| DEL-05 | Local writes recall delegations | "NAS writer during the holder's write"; "... holder's rename": non-blocking write open inside a RENAME -> EWOULDBLOCK and a recall | linux-unit | yes: "DEL-05" in src/tests_state.zig, "the holder's own WRITE" |
| DEL-07 | Rename and unlink recall delegations; Watching costs scale with delegations, not directory size | LEASE 30, folder of 4,000: rename over, rename, unlink, link, chmod, chown, touch of the delegated file -> CB_RECALL in 1 s; 500 other files changed -> no recall, one inotify watch | wire/vm | yes: wire:test_changes_no_lease_sees |
| DEL-08 | Rename and unlink recall delegations | "Lost notification" (strace fakes `inotify_add_watch`): chmod -> recalled in 1 s at LEASE 2 and 5, 10 s at LEASE 90 | wire/vm | yes: wire:test_lost_notification |
| DEL-09 | Rename and unlink recall delegations | each of the six recorded fields altered alone -> sweep recalls; an event from before the grant or inside the holder's change -> kept | linux-unit | yes: "DEL-09" in src/tests_state.zig |
| DEL-12 | Callback security and versioning | CB_COMPOUND: AUTH_SYS, minor 1 and 2 as the session | unit | yes: wire:test_callback_header |
| DEL-13 | Callback security and versioning; Single back channel per session; Back channel follows the connection; Change attribute follows ctime | 4.1, 4.2 and `nconnect=4` mounts with a delegation: server appends, chmods, renames over, removes -> each done in 2 s, the next access shows it; again after a TCP reset, clean umount | kernel | yes: kernel:test_server_changes_a_delegated_file |
| DEL-15 | Revocation after an unanswered lease | a parked revoked delegation blocks neither a deny-READ open nor a new grant | linux-unit | yes: "a parked revoked" |
| DEL-16 | Revoked delegations are reported | "Client purges after revocation"; DELEGRETURN frees too; DELEG_REVOKED on every listed use; dropped after 10 leases, flag clear | unit | yes: wire:test_revoked, "a revoked delegation stateid answers" |
| DEL-19 | Revocation keeps courtesy state; Courtesy clients | courtesy client, recall unanswered for a lease -> revoked; opens and session revive | unit | yes: "revoking a courtesy client" |
| DEL-20 | Stale-session recall rejections free immediately | BADHANDLE or BAD_STATEID after the OPEN's slot moved on -> freed a lease later, not moved -> parked; BADHANDLE with no links left -> freed at once, not so BAD_STATEID or one link | unit | yes: "DEL-20" in src/tests_state.zig |
| DEL-22 | Back channel follows the connection | connection closed, or CB_RECALL write fails -> CB_PATH_DOWN until the bind; not for a session that never asked | unit | yes: "a lost backchannel", "a CB_RECALL is left to", wire:test_back_channel |
| DEL-25 | Pending recalls resume after BIND_CONN_TO_SESSION | LEASE 3: "Recall after rebind" -> sent 20 to 200 ms after the bind; a bind at 2 s does not extend the lease | wire/vm | yes: wire:test_state.Delegations.test_rebind |
| DEL-26 | Pending recalls resume after BIND_CONN_TO_SESSION | recall pending, client makes a new session with a back channel instead -> recall sent on it [?] | wire/vm | yes: wire:test_new_session |
| DEL-27 | Callback DELAY is retried | seven DELAYs -> waits 100, 200, 400, 800, 1600, 2000, 2000 ms; sequence id reused only as the spec lists; an answer resets the wait | unit | yes: "DEL-27" in src/tests_state.zig |
| DEL-28 | Macs never get back-channel status flags | "Mac loses its connection"; revoked one kept past 10 leases until DELEGRETURN, FREE_STATEID or client release | unit | yes: "DEL-28" in src/tests_state.zig, "apple.com keeps", wire:test_back_channel |
| DEL-30 | Single back channel per session | bind connection 1, then 2 -> recalls on 2 only; 1 closes -> nothing; 2 closes -> CB_PATH_DOWN, nothing on 1 | wire/vm | yes: wire:test_one_back_channel |
| DEL-32 | The holder's own changes keep its delegation | WRITE, SETATTR (mode, size, mtime), COPY, CLONE (/btrfs), ALLOCATE, DEALLOCATE, truncating OPEN, RENAME, LINK, REMOVE of one of two names -> no CB_RECALL, lease back; "Holder removes its delegated file" -> recalled | linux-unit | yes: wire:test_holder_keeps_it, "the holder's COMMIT" |
| DEL-35 | The holder's named-attribute changes keep its delegation | holder's create, WRITE, truncating OPEN, SETATTR of size, REMOVE, RENAME of a named attribute -> kept; another client's meanwhile -> DELAY and recalled | linux-unit | yes: wire:test_holder_keeps_it, "the holder's own WRITE" |
| DEL-36 | Another client's change recalls first | B: RENAME, LINK, REMOVE, SETATTR of mode and of size, WRITE, an OPEN for writing alone and before WRITE, COPY, CLONE, ALLOCATE, truncating OPEN, named-attribute WRITE -> DELAY, one CB_RECALL to A, file unchanged; OK after DELEGRETURN; "Two holders" | wire/vm | yes: wire:test_another_clients_change, wire:test_open_for_writing |
| DEL-38 | Another client's change recalls first | "A reader that keeps reopening", 10 opens/s -> B's REMOVE succeeds; A gets a delegation again 60 s later (docs/features.md); none while any client's change runs | wire/vm | yes: wire:test_reader_that_keeps_reopening, "DEL-38" in src/tests_state.zig |
| DEL-39 | Another client's change recalls first; Hard links share one identity | delegated through one name; B's SETATTR of mode through a second hard link, and through one in a nested export -> DELAY and a recall in both | wire/vm | yes: wire:test_hard_links |
| DEL-41 | Only real changes recall | COMMIT by anyone -> OK; B without write on the directory: REMOVE, RENAME out and in, LINK -> ACCESS; a file as the directory -> NOTDIR; under a ro rule -> ROFS; A's delegation held throughout | linux-unit | yes: wire:test_refused_changes, "a second holder" |
| DEL-42 | The holder writes back during its recall | "Holder flushes during the recall"; its lease is let go from the first write | linux-unit | yes: "a second holder" |
| DEL-43 | Pending recalls resume after BIND_CONN_TO_SESSION | the write of a CB_RECALL fails: with its delegation returned meanwhile, given up after a lease, or a newer recall waiting behind it -> the next callback has the sequence id the client expects | unit | yes: "DEL-43" |

## [read-path](../../openspec/specs/read-path/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| RP-01 | Grant the client's transfer sizes | ask 64 KiB, 1 MiB + 4 KiB, 4 MiB -> granted 65536, 1052672, 1052672; maxread 1048576 in each; READ count 2^20 + 1 and 2^32-1 -> 1048576 bytes, eof only at the end | wire | yes: wire:test_transfer_sizes |
| RP-03 | Zero-copy READ; READ past the end | 10-byte file, READ at 9, 10, 11, 2^63-1, 2^63, 2^64-1, last in the compound and before a GETFH -> 1 then 0 bytes, eof; barge still answers | wire + wire/arm | yes: wire:test_read_past_the_end |
| RP-04 | Zero-copy READ; No Nagle delay | strace: READ last and uncached -> `sendfile`, no `pread`; before a GETFH, or cached -> no `sendfile`; same bytes and padding for lengths 0, 1, 3, 4, 1 MiB; TCP_NODELAY on every accepted socket | wire/vm | yes: wire:test_sendfile |
| RP-05 | Files larger than 2 GiB | WRITE 8 KiB across 2^31 and 2^32, COMMIT, read back after a restart; SETATTR size 5 GiB, then SEEK, READ_PLUS, COPY, ALLOCATE past 4 GiB -> right offsets, no NOENT or FBIG | wire/arm | yes: wire:test_large_files, "asks for O_LARGEFILE" |
| RP-06 | File shrinking mid-send | client asks 1 MiB and does not read; file cut to 10 bytes; drain -> connection closed; same slot and sequence id on a new one -> OK, 10 bytes. Twin: client resets mid-send, no cut -> slot takes its next id | wire | yes: wire:test_file_shrinks_mid_send |
| RP-07 | Worker threads per connection | WORKERS absent, 1, 8 -> 4, 1, 8 threads per connection, gone after it; with 4, a blocked compound does not hold back another slot | wire/vm | yes: wire:test_workers |
| RP-08 | One stalled client does not stop the others | client A asks 8 READs of 1 MiB and stops reading, by sendfile and in the reply; twins: 8 connections stop inside a short record, or inside a WRITE of 1 MiB from another address -> client B is answered in 1 s | wire | yes: wire:test_a_stalled_client_holds_up_no_other |
| RP-09 | Worker threads per connection; READ of special files; What COPY takes | anonymous READ and COPY source on a FIFO, socket and device, 4 times -> error at once (READ: WRONG_TYPE), another client is still answered | wire | yes: wire:test_special_files (sockets and devices on Linux) |
| RP-11 | Large compounds | "63 files per compound", distinct contents; 256 operations run, 257 -> TOO_MANY_OPS and nothing runs; second file missing -> stops with NOENT, first file's data kept | wire | yes: wire:test_large_compounds |
| RP-12 | Current stateid | OPEN, READ, CLOSE in one compound; after PUTFH, LOOKUP, CLOSE or with none set -> BAD_STATEID; SAVEFH ... RESTOREFH brings it back | wire | yes: wire:test_current_stateid |
| RP-13 | Oversized reply cut at the overflowing operation | "Batch too big"; overflow by READ, READDIR, GETATTR, and by an operation that finds under 8 bytes left; cachethis -> REP_TOO_BIG_TO_CACHE, replayed; connection and slot stay usable | wire | yes: wire:test_reply_too_big |
| RP-14 | Grant the client's transfer sizes; Oversized reply cut at the overflowing operation | READ 1,000,000 bytes, then a last READ of 1 MiB; and one 1 MiB READ on a 64 KiB session -> the reply never exceeds the session's ca_maxresponsesize | wire | yes: wire:test_session_response_size |
| RP-15 | One stalled client does not stop the others | half a WRITE of 1 MiB, and 4 long replies nobody reads -> closed after 10 to 30 s without a byte; a request that trickles in for 12 s, and 4 READs by sendfile nobody reads -> served | wire | yes: wire:test_a_shared_buffer_is_not_kept |
| RP-16 | Vanished clients | a silent connection -> the kernel's keepalive timer runs, 300 s at most | wire/vm | yes: wire:test_keepalive |
| RP-17 | Oversized reply cut at the overflowing operation | 64 KiB session: READ of 1 MiB on a file of 1 byte or 8 KiB, before another operation or with cachethis -> all of the file | wire | yes: wire:test_short_file_on_a_small_session |

## [write-path](../../openspec/specs/write-path/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| WP-01 | Writes need a writable export | every mutating operation of the spec, COMMIT, OPEN for write and create, named-attribute create, WRITE, SETATTR, REMOVE: with WRITABLE 0 and an `ro` rule -> ROFS, tree unchanged; `rw` turned `ro` over a restart -> reclaim for write and bypass WRITE ROFS, read opens reclaim | wire | yes: wire:test_read_only |
| WP-03 | Cross-export rename and link refused | sibling exports, and an export and its nested one, both directions -> XDEV, both sides unchanged | wire | yes: wire:test_cross_export |
| WP-04 | Stable writes are durable on reply; Unstable writes start writeback | strace, aarch64 and arm: DATA_SYNC4, FILE_SYNC4 -> fsync before the reply, committed FILE_SYNC4; UNSTABLE4 at 0 and past 4 GiB -> sync_file_range of exactly that range, no fsync; COMMIT of part of the file -> fsync | wire/vm + wire/arm | yes: wire:test_durability |
| WP-06 | Storage errors are mapped | 16 MiB filesystem: WRITE, FILE_SYNC4 WRITE, COPY until full -> NOSPC, verifier moved; space freed, same open -> OK; WRITE at 2^44 on ext4 -> FBIG | wire/vm | yes: wire:test_full_disk, "a full disk, a quota" |
| WP-07 | Storage errors are mapped; Largest offset; SETATTR of size, mode, owner, group and times; Attribute size limits | offsets and sizes 2^63-1, 2^63, 2^64-1 in WRITE, SETATTR size, COPY (each side), CLONE, ALLOCATE, DEALLOCATE, SEEK, READ_PLUS, named-attribute WRITE and SETATTR -> a status (writes: FBIG or INVAL), nothing written, the same process answers | wire + wire/arm | yes: wire:test_huge_offsets |
| WP-08 | Write verifier moves on failure | failed COMMIT -> low half moves, boot half stays; success, DELAY, STALE -> unmoved; restart -> boot half moves | wire/vm | yes: wire:test_write_verifier |
| WP-10 | OPEN create modes | GUARDED4 new -> made, existing -> EXIST; UNCHECKED4 on an existing file -> content and mode kept, with size 0 -> cut and in attrset | wire | yes: wire:test_open_create_modes |
| WP-11 | OPEN create modes | A has the file open for both with deny WRITE (so no delegation); B: OPEN UNCHECKED4 with size 0 -> SHARE_DENIED, content intact | wire | yes: wire:test_open_create_modes |
| WP-12 | OPEN create modes | EXCLUSIVE4_1 and EXCLUSIVE4 retried on a new session and after a restart -> same file; other verifier, size or times -> EXIST; also squashed with mode 0444 | unit | yes: "EXCLUSIVE4_1 and EXCLUSIVE4 store", "EXCLUSIVE4_1 under all_squash" |
| WP-14 | OPEN create modes | 4.1 and 4.2: `O_CREAT\|O_EXCL` new -> file, again -> EEXIST; two mounts race for a name 200 times -> one winner each | kernel | yes: kernel:test_exclusive_create |
| WP-15 | Client-supplied modes are not masked | barge under umask 077: OPEN create, EXCLUSIVE4_1, CREATE with 0, 0644, 0666, 0777 -> that on disk, squashed or not; directories 02775, 01777 -> on disk, or mode not in attrset | wire/vm | yes: wire:test_modes_are_not_masked |
| WP-16 | CREATE makes directories and symlinks | NF4DIR with a mode, NF4LNK dangling -> made and current; REG, BLK, CHR, SOCK, FIFO, type 99 -> BADTYPE, nothing made; existing name -> EXIST | wire | yes: wire:test_create_types |
| WP-17 | OPEN create modes | barge killed (strace) as it stores the verifier of an EXCLUSIVE4_1 create -> no file is left | wire/vm | yes: wire:test_killed_in_an_exclusive_create |

## [nfsv42-extras](../../openspec/specs/nfsv42-extras/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| NX-01 | Server-side COPY; What COPY takes | 9 MiB source on ext4, target on ext4 and on btrfs at an offset: count 0, 4 MiB - 1, 4 MiB + 1 -> 4 MiB, 4 MiB - 1, 4 MiB, a loop gives the same bytes; UNSTABLE4, verifier of the next COMMIT; source offset or offset + count past EOF -> INVAL (RFC 7862 15.2.3) | wire/vm | yes: wire:test_copy |
| NX-02 | Server-side COPY; ALLOCATE and DEALLOCATE | "cp of a 128 MiB file" at 4.2 -> cmp equal, 32 COPYs in the log, no READ or WRITE; `fallocate -p` -> zeros on a second mount, blocks freed; at 4.1 cp -> WRITEs, same bytes | kernel | yes: kernel:test_copy_and_punch |
| NX-04 | Server-side COPY | source `ro` -> OK, host not admitted or mode closed -> ACCESS; target `ro` -> ROFS | unit | yes: "cross-export RENAME", "with SQUASH, LOOKUP" |
| NX-05 | Server-side COPY | target stateid of a read open -> OPENMODE, another client's -> BAD_STATEID; source unlinked but open -> OK; retry of a cached COPY -> written once | wire/vm | yes: wire:test_copy |
| NX-06 | SEEK | hole, data, hole, data: DATA and HOLE from 0, inside each run, at size - 1 -> the boundary; no more data -> eof; past size -> NXIO; wholly sparse and empty files | wire/vm | yes: wire:test_sparse (Linux) |
| NX-07 | ALLOCATE and DEALLOCATE | ALLOCATE past EOF -> size and blocks grow, old bytes kept; full disk -> NOSPC; length 0 -> INVAL; read open -> OPENMODE; DEALLOCATE unaligned, and past EOF -> only that range zero, blocks fall, size same | wire/vm | yes: wire:test_allocate |
| NX-09 | READ_PLUS | offsets in data, on the edge, in a hole, in a trailing hole, at EOF -> one segment, clipped at the edge and at count, eof only at size; a loop rebuilds the file; 64 KiB session -> reply within it | wire/vm | yes: wire:test_sparse (Linux) |
| NX-10 | CLONE where reflink exists | btrfs -> OK, a later write to the clone leaves the source; ext4 -> NOTSUPP; across -> XDEV; one 4 KiB block; source range past EOF -> INVAL | wire/vm | yes: wire:test_clone |

## [nas-service](../../openspec/specs/nas-service/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| SV-01 | OpenRC service | init script through the release symlink with a decoy conf.d beside it -> `/etc/conf.d/barge` applies; needs net and localmount; BARGE_DIR absent or table unreadable -> start_pre fails | static | yes: ci:test_init_script, ci:test_init_script_reads_conf_d_itself |
| SV-02 | OpenRC service | after a NAS reboot the service runs from the `default` runlevel | manual | - |
| SV-03 | Settings passed as arguments; State and log locations | all 11 settings non-default -> argument n is setting n and barge's start line shows them; defaults as in the spec; BARGE_EXPORTS empty, `0`, path -> unset, 0, exported; directory BARGE_STATE or /var/lib/barge, log /var/log/barge.log | wire | yes: wire:test_settings, ci:test_init_script_reads_conf_d_itself |
| SV-06 | Per-operation log toggled at runtime | LOG 0: no COMPOUND line; USR1 -> lines; USR1 -> none; same pid, open still valid, no grace; also with DELEGATIONS 0 and under load | wire/vm | yes: wire:test_log_toggle |
| SV-07 | File-descriptor limit raised at start | soft 1024 of hard 4096 -> 4096 in /proc/PID/limits and in the log line with the table sizes; hard 1024 -> starts and logs it; soft above the budget -> unchanged | wire/vm | yes: wire:test_descriptor_limit |
| SV-08 | Cutover without hanging clients | stub ssh, umount, sudo, git -> order: asus consumers, asus umounts, Mac umounts, nfsd stop, port check, barge enable and start, remounts at 4; an umount fails -> nfsd not stopped; port busy -> barge neither enabled nor started; rollback steps present | static | yes: ci:test_cutover |

## [delivery](../../openspec/specs/delivery/spec.md)

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| DL-01 | CI gates on tests | `check.sh` with stub tools: Zig 0.17.0, red fmt, red unit test, red installer test, one at a time -> non-zero exit, no NAS artifact; all green -> one | static | yes: ci:test_every_check_gates_the_build |
| DL-02 | CI gates on tests | scratch repository with the hooks: commit, merge, rebase, reset of main -> one run of the newest commit each; a branch commit -> none; a move during a run -> a second run | static | yes: ci:test_each_move_of_main_runs_once, ci:test_a_move_during_a_run_runs_again (macOS) |
| DL-03 | CI gates on tests; Resilient install | the workflow runs the installer's tests with Linux tools for a push and a pull request, and holds no install step or SSH key | static | yes: ci:test_workflow |
| DL-04 | Cross-build with provenance | `artifact.py` on the built binary -> commit, SHA-256 of the file, 0.17.1, arm-linux-musleabi, generic+v7a, and a 32-bit ARM ELF; once promoted `barge` and `barge.json` are one release | static | yes: ci:test_provenance, ci:test_the_nas_build_is_32_bit_arm (after gate.sh built it), ci:test_killed_anywhere |
| DL-05 | Immutable, ordered releases | older sequence, same sequence with another SHA, bad checksum, retry, rollback -> `current`, `previous`, high-water mark, config and key as specified | static | yes: ci:test_atomic_release_rejects_bad_upload_and_stale_run (Linux tools; skipped on the Mac) |
| DL-06 | Immutable, ordered releases | `promote.sh` killed before each `mv`, `ln`, `sync`, on a first install and an upgrade -> binary, JSON and init script always from one complete release; a rerun finishes | static | yes: ci:test_killed_anywhere |
| DL-07 | Immutable, ordered releases | promotions n and n + 1 at once, 50 times -> one at a time, `current` is n + 1 | static | yes: ci:test_two_at_once |
| DL-08 | Resilient install | main moves on while the checks of the older commit run -> the older is never installed, the newer is | static | yes: ci:test_a_commit_main_left_is_not_installed (macOS) |
| DL-09 | Resilient install | SSH refused, dropped at scp and at promotion -> fresh stage after 5, 10, 20, 40, 80 s, then failure; 10 s connect timeout; checksum or provenance error -> no retry | static | yes: ci:test_retries, ci:test_retries_ssh_255_and_logs_each_attempt, ci:test_scp_failure_retries_only_when_ssh_probe_exits_255, ci:test_promote_connection_drop_retries_from_mktemp, ci:test_exhausted_retries_logs_all_attempts_and_fails, ci:test_validation_failure_does_not_retry, ci:test_provenance_error_fails_before_ssh |
| DL-10 | Resilient install | connection lost after publishing -> retry says `Already installed`, exit 0; sequence not above the NAS's (manual install, lost sequence file) -> exit 3, the sequence not used up, not reported as deployed | static | yes: ci:test_connection_lost_after_publishing, ci:test_a_sequence_behind_is_no_success |
| DL-12 | Install never restarts the service | promotion with stub rc-service, rc-update, kill, pkill and the old binary running -> no stub called, process alive on the old file | static | yes: ci:test_the_service_goes_on |
| DL-13 | Merge gate | red branch by merge, fast-forward, reset, `update-ref`, `branch -f`, `commit --no-verify` or a push to a remote's main -> refused, main unmoved, failed step named; two green branches red together -> refused; a passed tree and a rollback -> no run | static | yes: ci:GateTest (macOS) |
| DL-14 | What the gate checks | `gate.sh` with one tool missing or one step red at a time -> that step FAILED, the rest still run, exit 1; a test run with no test, all skipped, a dead or hung process, a module that does not load, a guest that does not boot -> FAILED; the CI cache past 3 GB is emptied | static | yes: ci:test_every_check_gates_the_build, ci:test_a_missing_tool, ci:test_a_test_run_without_a_passed_test, ci:Runner, ci:test_the_cache_is_emptied |

## Hostile input and chaos

No spec names these; RFC 8881 decides, and always: the process lives, another client is served, nothing outside the export changes.
`tests/wire/fuzz.py` and `tests/kernel/chaos.py` take other seeds and longer runs by hand.

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| HX-01 | whole protocol | valid compounds of every operation with fields, lengths, bitmaps, stateids, names, record marks, RPC headers and callback replies changed, by a fixed seed -> every request answered, a second client served after each, memory and descriptors bounded | wire | yes: wire:test_fuzz |
| HX-02 | Sessions | READ_PLUS after EXCHANGE_ID alone, after DESTROY_SESSION and after a client restart in the same compound -> a status, no crash | wire | yes: wire:test_no_session |
| HX-03 | Operations without a session run alone | REMOVE, CREATE, SETATTR behind an EXCHANGE_ID and no SEQUENCE -> an error and nothing done; an unknown operation first -> OP_ILLEGAL or OP_NOT_IN_SESSION, log on | wire | yes: wire:test_first_operation |
| HX-04 | Attribute bitmaps | all bits of four words set in GETATTR, READDIR -> OK; in VERIFY, NVERIFY, SETATTR, CREATE -> an error | wire | yes: wire:test_bitmaps |
| HX-05 | Every request gets an answer; RPCSEC_GSS refused | tag of 5000 bytes; EXCHANGE_ID with SP4_MACH_CRED; CREATE_SESSION with RPCSEC_GSS callbacks -> an error, connection stays | wire | yes: wire:test_unanswered |
| HX-06 | What COPY takes; Attribute names | COPY to and from an attribute's handle -> refused, or the attribute's value; RENAME to its own name keeps it; REMOVE of `b\0c` leaves `b` | wire | yes: wire:test_attribute_handles |
| HX-07 | Export boundary | SETATTR of mode, times, size, owner on a symlink that leads out of the export -> the target is untouched | wire | yes: wire:test_symlink_out_of_the_export |
| HX-08 | Byte-range locks | LOCK of the last byte, 2^64-1 to the end -> LOCKU frees it and CLOSE works, or INVAL | wire | yes: wire:test_last_byte_lock |
| HX-09 | Connections | 120 connections with 100 descriptors -> the first client is served on, new ones again once the others close | wire | yes: wire:test_out_of_descriptors |
| HX-10 | Delegation recall | the holder stops reading its only connection with 2 MiB of replies due, another removes the file -> a third client is served | wire/vm | yes: wire:test_holder_that_stops_reading |
| HX-11 | Restart, sessions, recall, locks | two Linux mounts, 4.2 and 4.1, random operations mirrored on ext4, a counter under a lock and files the server changes; barge killed, stopped, connections reset or cut past a lease -> same trees, bytes and times, count exact, nothing hangs, clean kernel log | kernel | yes: kernel:test_chaos |
| HX-12 | Access checks, no squash | root in a directory of mode 0640 and 0000 -> LOOKUP and READDIR OK, as on the server | wire/vm | yes: wire:test_root_without_mode_bits |
| HX-13 | Argument checks | OPEN with share_access 0 and 4, operation 10044, owner 4294967295, a session with 0-byte replies -> INVAL, OP_ILLEGAL, INVAL or BADOWNER, TOOSMALL | wire | yes: wire:test_invalid_arguments |
| HX-14 | File attributes | GETATTR type and rawdev of a socket, a character and a block device, a FIFO | wire/vm | yes: wire:test_types |
| HX-15 | whole protocol | simulate.py, fixed seeds: three clients, local changes and restarts at random -> every status, stateid, recall, byte, name and change attribute as its model of the RFC says, nothing left open at the end; the gaps it avoids are named in AVOID | wire | yes: wire:test_seeds |

## Properties

src/tests_properties.zig makes random steps from fixed seeds and compares every reply and table with a small model; a failure prints
the seed and the shortest list of steps that still fails. [GUIDE](../GUIDE.md#tests-and-probes) says how to run more seeds.

| id | requirement | check | level | covered by |
|---|---|---|---|---|
| PROP-01 | Byte-range locks | LOCK, LOCKT, LOCKU, CLOSE by three owners with two opens each, bytes 0 to 16 and the last three, any type, length and seqid -> OK, DENIED naming a lock in the way, INVAL, OLD_ or BAD_STATEID as a table with one lock a byte says; same bytes held | unit | yes: "PROP-01" |
| PROP-02 | Sessions | four slots, two about to wrap: next, repeated, changed, skipped and old ids, cached or not -> a CREATE runs once; the same reply, RETRY_UNCACHED_REP, SEQ_FALSE_RETRY or SEQ_MISORDERED, byte for byte | unit | yes: "PROP-02" |
| PROP-03 | Share reservations | OPEN, upgrade, OPEN_DOWNGRADE, CLOSE by four owners of two files, any access, deny and seqid -> status, seqids over the wrap and what stays open as a table says | unit | yes: "PROP-03" |
| PROP-04 | Directory paging | random names, attributes and maxcounts; on Linux what is listed is removed between pages -> each name once, pages within maxcount and with no room for the next entry, TOOSMALL only when one does not fit, eof at the end | unit | yes: "PROP-04" |
| PROP-05 | Named attribute cookies | attributes added and removed between pages -> those there throughout listed once, none after its removal | unit | yes: "PROP-05" |
| PROP-06 | Exports-table mode | random tables with quotes, escapes, comments, continued lines and repeated paths -> the same paths and rules; the longest prefix is a host's rule, the first of equals; a changed byte -> a table or an error | unit | yes: "PROP-06" |
| PROP-07 | Host-specific visibility of the pseudo-root; Nested exports | exports at random places of a tree, each for some of three hosts, every path -> LOOKUP, READDIR and LOOKUPP agree on what a host sees there | unit | yes: "PROP-07"; fails: LOOKUPP from a closed export's pseudo-directory to a plain directory of the export around it |
| PROP-08 | whole protocol | random bytes, random compounds and compounds with bytes changed, small sessions -> a COMPOUND4res that decodes to its last byte, stops at the first error and fits the session; GARBAGE_ARGS only for changed ones | unit | yes: "PROP-08"; fails: an unnamed operation where the reply is nearly full |
| PROP-09 | SETATTR of size, mode, owner, group and times | any subset and values, on a file and a directory -> GETATTR gives them back and all else as it was; a bad time INVAL, one barge does not set ATTRNOTSUPP, nothing changed | unit | yes: "PROP-09"; ids and set-id bits only as root, in the guest |
| PROP-10 | Attribute bitmaps | GETATTR with none to six words of any density -> just the supported ones asked for, values that fill the reply | unit | yes: "PROP-10" |
| PROP-11 | Handles are authenticated | any handle with each bit changed, a byte short, or under another key -> refused | unit | yes: "PROP-11" |
| PROP-12 | Exports-table mode | lists of networks, hosts one bit away -> permitted when they share a prefix; the same after printing and parsing | unit | yes: "PROP-12" |
| PROP-13 | Access checks | every mode, owner, group and other -> the first class that fits decides; data is the owner's whatever the mode | unit | yes: "PROP-13" |
| PROP-14 | Every request gets an answer | random values, cut into random fragments -> read back as written, padded with zeros; short or too long -> an error | unit | yes: "PROP-14" |
| PROP-15 | Every request gets an answer | call headers and session arguments, right but for a word, a byte or their end -> the generated decoders and the hand-written ones read the same, or both refuse | unit | yes: "PROP-15" |
