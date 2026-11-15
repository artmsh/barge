# barge features

barge serves the owner of a small NAS: a WD EX2 with one ARMv7 core and 512 MB of RAM, running Alpine on a self-built 6.12 kernel. The owner reads and writes it from three kinds of client: a Mac (macOS 27, NFSv4.1), Linux machines (kernels 6.17 and 6.18, NFSv4.2), and the owner's own NFSv4.2 clients (glance, vitrine through tender, a TV file browser). Its stock kernel nfsd served NFSv3 only, with a 64 KiB `max_block_size`. The founding request (lathe-tutorials#54 (lathe-tutorials#54)) asked for "parallel reads, latest version of protocol and large blocks". barge was built part by part in the Lathe tutorial *nas-nfs-server-zig* (Parts 1–13, verified at NFSv4.2 on 2026-11-09). It has served the NAS on port 2049 in place of kernel nfsd since 2026-11-09 (#2). The same person maintains it as a developer.

Every line below completes the sentence **"As a user I want to …"**; under *Maintaining barge* it is **"As a developer I want to …"**. Each line ends with its origin:

- a tutorial part (`P<n>`);
- an exercise (`ex<n>-<m>`, 1-based like the repository's branches);
- an issue on [https://github.com/artmsh/barge](https://github.com/artmsh/barge/issues) (`#n`);
- or a commit.

A chain such as `P6 → ex7-1 → #9` means each step replaced the one before; the line describes the last. Measurements name the client and host they come from. Known limits are listed separately at the end, so a wanted outcome is not mistaken for a guarantee.

From `fc32cfe` on, main goes beyond the tutorial text: Part 13 still calls SETATTR unsupported. Main reaches the NAS in two steps (see *Running it on the NAS*):

1. CI installs every commit that passes.
2. A deliberate service restart activates it. Until then the service keeps running the binary it was started with.

## Mounting the NAS

- … mount the NAS from Linux with `vers=4.2` and from the Mac with `vers=4.1`, with nothing but one TCP port, in order to leave kernel nfsd's NFSv3 and 64 KiB blocks behind with a server that is an ordinary program. NFSv4.1 needs no rpcbind or mountd, so barge is an ordinary process: program 100003, version 4, minor versions 1 and 2. It listens on port 20490 by default and on 2049 on the NAS. macOS `mount_nfs` refuses `vers=4.2`; the Mac reaches 4.2 only through barge's own clients. EXCHANGE_ID takes client owners up to 1024 bytes: macOS 27 sends 151, and a 128-byte limit failed every Mac mount with EIO. (P1, P13, `aee1177`, `f767d48`)
- … mount shares either below one exported tree (`BARGE_DIR`, `/mnt/HD/HD_a2` on the NAS) as `HOST:/<share>`, or from an `/etc/exports`-syntax exports table (`/etc/barge.exports` / `BARGE_EXPORTS`) behind an NFSv4 pseudo-root `/`. Single-tree mode was the initial cutover shortcut; `#27` restores multi-export per-share permissions with pseudo-root browsing (`PUTROOTFH`, `LOOKUP`, `LOOKUPP`, `READDIR`, `GETATTR`, `ACCESS`, `SECINFO`, `SECINFO_NO_NAME`), intermediate pseudo-directories, nested sub-exports (`Media/icloud`), per-export `fsid` and `mounted_on_fileid`, and export-specific host visibility (unless `/` itself is exported, a host only sees exports and pseudo-directories it is permitted to reach). (`#2` → `#27`, `fc32cfe`)
- … see true sizes, free space, times and link counts in `ls -l`, `df` and Finder. The Mac asks for 45 attributes at mount, and a GETATTR answers only the bits the server supports. Each fix below has a reason:
  - Free space (attributes 21–23 and 42–45) is needed because `df` showed 0 without it. (ex2-1, dropped in the Part 13 merge, restored in `fc32cfe`)
  - `space_used` is counted per object. Before, `ls -l` printed `total 2806883712`. (`45b7368`)
  - `change` is the ctime. chmod, ln, rm and rename move only the ctime, so a Mac served the old bytes for 70 s after a change. Now it sees them within 10 s. (P2, `169b7b1`)
- … list directories that are being changed and paths of any length. Two mechanisms carry this:
  - **READDIR cookies.** A cookie is the entry's own `d_off`. With positions counted by barge, an `rm -r` that removed what it was listing made the next READDIR skip entries. (`fc32cfe`)
  - **Unreadable entries.** An entry barge cannot describe comes back with `rdattr_error` instead of being dropped. A silent drop cost vitrine 149 photos whose paths exceeded the old 128-byte handle. Since Part 10 a handle carries no path, so path length no longer matters. (`310a0e8`, `592c604`, P10)

## Reading fast

- … read a file in as few round trips as the client allows, in order to load a 457 KB photo in one READ instead of nfsd's seven at 64 KiB. barge grants the request and response sizes the client asks for, up to 1 MiB + 4 KiB, and never lowers `maxread`. On the Mac, a server that lowered it to 64 KiB split each 1 MiB block into 16 READs. (P1, P3)
- … have bulk reads run as fast as one core and the wire allow, in order to stream video and copy large files off the NAS:
  - **sendfile.** When READ is the compound's last uncached operation, the data leaves through `sendfile`, which removes one copy. A cold 256 MiB read from the three wired Linux hosts went from 58–64 MB/s to 68–90 MB/s, and a warm one reaches 110.8 MB/s, the gigabit wire. On a Mac build, Darwin's `sendfile` sends the RPC header in the same call. (P5, ex5-1)
  - **Files over 2 GiB.** Every open that reads or writes data asks for `O_LARGEFILE`. barge opens by handle with a raw syscall, which gets no flag from libc, and the NAS's 32-bit kernel refused to open such a file (READ answered NOENT) and stopped writes at 2^31−1 (FBIG). Checked on the NAS from nixos-vm with 32 MiB written across 4 GiB: the client, the NAS disk and a fresh mount read back the same MD5. (#31)
  - **A file that shrinks mid-send.** The connection is closed rather than padded with zeros, and the slot is given back, so the client's retry really runs. (ex5-2, `8dbd508`)
  - **Workers.** WORKERS threads per connection (4) overlap waiting, not computing. On one core, 1, 2, 4 and 8 workers read at the same speed: 3.2–3.6 s of kernel time against at most 0.13 s in user space. (P4)
- … get small files and metadata in milliseconds, in order that browsing a folder is not paced by the network stack. Every connection sets `TCP_NODELAY`, as nfsd does. Without it, a READ sent as header plus `sendfile` met Nagle and delayed ACK, and each small file took 46.9 ms; with it, 5.35 ms. (P13)
- … reopen and reread a file without asking the server again, in order that tools which open the same file repeatedly cost nothing on the wire. barge grants read delegations; a delegation lets the client cache the file until barge recalls it. From laptop-mbp, 1,000 open/read/close cycles cost 2.5–3.3 ms each and 2,017 compounds without a delegation, and 25 µs each and 19 compounds with one. Delegations are granted only for read opens and only to a client with a back channel. A write open never gets one, since the client's own first WRITE would recall it. (P8, `fc32cfe`)
- … read many small files in one round trip, the vNFS way ([Chen et al., 2017](https://dl.acm.org/doi/10.1145/3116213)), in order that a client which batches is not held to one file per round trip. barge supports this three ways:
  - A compound may carry up to 256 operations.
  - The current stateid (§16.2.3.1.2) lets an OPEN, READ and CLOSE share one compound.
  - A reply that would not fit is cut at the operation that overflowed, which answers REP_TOO_BIG. The connection stays open.

  With 63 files per compound, `vread.py` reads 1,000 1 KiB files at 0.62 ms each, against 5.35 ms through the kernel client. Kernel clients ask for 8 operations per compound and do not batch, so this serves barge's own clients. (P13)

## Seeing changes made on the NAS

- … see a file the NAS changes under me (its shell, rsync, the torrent client) and not a cached copy. Each delegation holds a kernel read lease (`F_SETLEASE`), so any local open for writing breaks it. barge then sends CB_RECALL over the back channel, and the writer waits 2–9 ms. Before the leases, a delegation left the client stale for 60 s after such a change. Design choices and their reasons:
  - **The break arrives as real-time signal 34 through a signalfd.** Zig's `Io.Threaded` owns SIGIO, and SIGIO does not queue.
  - **Callbacks carry AUTH_SYS.** Linux refused an AUTH_NONE callback; the local writer then blocked 46.4 s and the client stayed stale.
  - **CB_COMPOUND carries the session's own minor version**, as RFC 8881 §19.2.3 requires of a 4.2 session.
  - **A recall unanswered after one lease is revoked.** barge releases its kernel lease descriptor (so any blocked writer goes ahead) and parks the slot as `.revoked` without blocking new grants, announcing `RECALLABLE_STATE_REVOKED` (`0x40`) in `SEQUENCE` and answering `DELEG_REVOKED` (`10087`) on `TEST_STATEID`, `READ`, `READ_PLUS`, `SEEK`, `COPY`/`CLONE` source and `OPEN` `CLAIM_DELEGATE_CUR` / `CLAIM_DELEG_CUR_FH` until `FREE_STATEID` or `DELEGRETURN` frees it, or after 10 leases. A `CB_RECALL` rejected with `BADHANDLE` or `BAD_STATEID` after the granting `OPEN`'s session slot moved on is freed on revocation instead of parked. Revocation also leaves courtesy client state intact.

  (P8, #5, #18)
- … keep seeing NAS changes after my client's TCP connection drops (a Wi-Fi roam, a NAT or firewall timeout, a reset), in order that a reconnect does not leave me reading an old copy. The back channel rides the connection, so when it closes—or fails a `CB_RECALL` write—barge puts the connection down (`loseBackchannel`) and recalls no more on it:
  - **Before:** the recall was revoked on the spot without telling the client. From laptop-mbp (Linux 6.17, `vers=4.2`), with the connection killed by `ss -K` and a line then appended on the NAS, the writer went through in 1 ms. The client read the old content for the rest of the run, and its DELEGRETURN at unmount got BAD_STATEID.
  - **Now:** SEQUENCE on the new connection carries CB_PATH_DOWN. Linux answers with BIND_CONN_TO_SESSION, and barge sends the waiting recall over that connection. In the same run the writer waited 4.1 s, until the client's next request, and the client read the new content. A server cannot open the connection itself, so an idle client costs more. At the production lease of 90 s, with no reads, the writer waited 48.3 s, where the kernel's `lease-break-time` of 45 s ends a lease break. The client read the old content until its renewal reconnected it, about 48 s after the drop. nfsd keeps the lease until the delegation comes back (`fl_break_time = 0`), so its writer can wait a whole lease. A recall still waits at most a lease and is then revoked, setting `0x40` for a broken client to purge cached state via `TEST_STATEID` and `FREE_STATEID`.

  Design choices and their reasons:
  - **The first recall goes 20 ms after BIND_CONN_TO_SESSION, not with it.** Linux drains its callback slot table while BIND_CONN is out and answers any callback NFS4ERR_DELAY (`callback_proc.c`). Sent at once, the recall got DELAY, and the writer waited 14.7 s, until the client's renew daemon returned the unused delegation.
  - **NFS4ERR_DELAY is retried, after 100 ms, doubling to 2 s.** The retry keeps the same CB_SEQUENCE id, because a failed CB_SEQUENCE leaves the slot unchanged (RFC 8881 §20.9.3). So does a recall whose connection closed before its reply: one id further would be SEQ_MISORDERED for good.
  - **Macs are never sent status flags (`CB_PATH_DOWN` or `0x40`).** macOS sends no BIND_CONN_TO_SESSION and turns unexpected SEQUENCE status flags into a full state recovery (`nfs41_sequence_get` maps them to SEQSTATUSERR), the path #7 loops in. barge spots a Mac by its EXCHANGE_ID implementation domain, `apple.com`, and keeps its parked `.revoked` records past 10 leases until `DELEGRETURN` or client release so its stateids still answer `DELEG_REVOKED`.

  (`bbc9d0c`, #18)
- … see a file replaced by rename (rsync's write-then-rename, `mv new.tmp file`) or deleted. A rename or unlink does not break a lease on the NAS's kernel; `F_SETDELEG` arrives only in 6.19. Before this fix, the client read the old file at 0, 5 and 30 s in 4 of 7 runs, and the kernel logged `fileid changed`. barge watches each delegated inode with inotify (`IN_ATTRIB`, `IN_MOVE_SELF`) and recalls in 1–3 ms. A sweep catches lost events by checking `F_GETLEASE` and the ctime. It runs every third of a lease and at least every 10 s, so a lost signal waits no longer than that. barge watches inodes, not directories, so a folder of 4,000 files does not wake it. (P9)
- … keep a handle valid when a folder above the file is renamed, and see hard links as one file, in order that `mv photos photos-2025` neither breaks open files nor slows the unmount. Each handle carries:
  - the kernel's own file handle (`name_to_handle_at`, which holds no path, or synthetic node id for the pseudo-root);
  - a type byte and a 1-byte export index (`0xff` for pseudo-root handles);
  - an 8-byte SipHash-2-4 tag keyed by `barge.key`.

  A forged, re-targeted (altered export byte), or stale (removed export index) handle fails verification and gets STALE, as nfsd's `sign_fh` answers. With path handles, that folder rename left two delegations on one inode, and the unmount took 10.26 s after ten CLIENTID_BUSY answers; with kernel handles it takes 0.018 s. The fileid stays `st_ino`: the owner rejected a hashed fileid as "not acceptable" because it breaks `du`, `cp -a` and `rsync -H`. The cost is that barge must run as root, since `open_by_handle_at` needs CAP_DAC_READ_SEARCH. The recall on folder rename that ex9-1 built for path handles was merged without its code, because a kernel handle survives the rename. (P2 → `310a0e8` → P9 → P10, `2c74c8f`, `#27`)

## Staying correct when clients retry, vanish or multiply

- … have a retransmitted request answered from cache rather than run twice. The Mac resends on the same slot and sequence after a reconnect. Without a cache that leaks an open, answers CLOSE with BAD_STATEID and reads the disk again. Each session has 64 slots, each caching up to 4 KiB of reply:
  - A request on the same slot and sequence with different arguments gets SEQ_FALSE_RETRY.
  - A compound that fails after SEQUENCE gives its slot back. Before this, one failure jammed the slot for good (fixed in Parts 4–11 on 2026-11-04).
  - The reply to CREATE_SESSION is kept as bytes and outlives DESTROY_SESSION, so its retry gets the same session.

  (P4, ex4-1, ex6-1)
- … mount the NAS from several machines, and several times from one Mac, at once. Each client owner gets its own record and session. History of the limit:
  - Before Part 6, one session served everyone. Two Linux readers then evicted each other: 30,167 CREATE_SESSIONs, and 1 MB/s for one of them.
  - Part 6 kept eight records. macOS takes a new client id for every mount and sends no DESTROY_CLIENTID at unmount, so four Mac mounts filled the table and `mount_nfs` failed with EIO.
  - Now 64 owners are served. The 65th gets RESOURCE, and an active client is never evicted for a new one.
  - The server state moved to the heap, and I/O threads got 1 MiB stacks, because the NAS's 32-bit address space ran out near 37 connections.
  - The NAS held 64 sessions in about 154 MiB.

  (P6 → ex7-1 → #9)
- … have a client that vanished release what it held, while one that only paused keeps everything:
  - **Lease.** 90 s, renewed by any SEQUENCE.
  - **Courtesy.** A client whose lease lapses becomes a courtesy client: it keeps its record, session, opens and delegations, and its next SEQUENCE revives them.
  - **Release.** A courtesy client that holds nothing is released after ten leases (900 s). One that holds opens or delegations has no time limit and is released only for another client (below), as nfsd's reaper keeps such a client until its client count reaches its limit or memory runs short. Ten leases was the limit for both until a Mac asleep longer than 15 minutes with a file open came back to BADSESSION and looped on reclaim (#7).
  - **Released sooner.** A new owner that needs a record takes the courtesy client with the fewest opens, then the longest idle time. Another client's LOCK, LOCKT or OPEN that a courtesy client's lock or share reservation refuses releases that client first, as nfsd's `lm_lock_expirable` and `nfs4_resolve_deny_conflicts_locked` do, so a client asleep with a lock does not block the others. An OPEN or LOCK that finds the open, lock-state or range table full releases the courtesy client idle longest that holds a slot in it; nfsd's shrinker releases courtesy clients in the same order when memory runs short.

  Part 7 released a client at the first expiry. With a 3 s lease, a paused reader recovered only by reopening its file. Courtesy follows RFC 8881 §8.4.3. (P7 → ex7-1)
- … unmount promptly. A second OPEN of a file by the same owner upgrades the existing open (§9.9), so one CLOSE ends it. When each OPEN made a new open, the Linux client forgot one after a restart, and its unmount retried DESTROY_CLIENTID ten times over 10.46 s; now it takes 0.19 s. DESTROY_CLIENTID answers CLIENTID_BUSY while the client still has a session, opens or delegations, as §18.50.3 requires. (P11 `325fa94`)
- … keep using and closing a file removed while open, without PUTFH answering STALE. Each open file holds one reference-counted descriptor (`O_PATH` on Linux) shared across opens of the same inode until the last CLOSE, client release or grace purge; PUTFH accepts link count 0 while an open or delegation holds that handle, so READ, WRITE, GETATTR (`numlinks` 0), OPEN_DOWNGRADE, LOCKU, DELEGRETURN and CLOSE succeed until the last close or return. At start-up, barge raises a soft `RLIMIT_NOFILE` below the table budget toward the hard limit and logs `RLIMIT_NOFILE` beside the table sizes. (#23)

## Surviving a restart

- … keep my handles valid across restarts, in order that open files and mounts outlive a new binary. The MAC key `barge.key` (16 bytes, mode 0600) is created once in the directory barge starts from (`/var/lib/barge` on the NAS). Losing it makes every client's handles STALE. (P10, P11, `fddc0e0`)
- … have a restarted barge accept connections at once. The listener sets `SO_REUSEADDR` without `SO_REUSEPORT`. Zig's `reuse_address` sets both, and two barges on one port would then split a mount between them. Without the flag, the restart met AddressInUse while old connections sat in TIME_WAIT, and a client's read waited 246.8 s. (P1 → P11)
- … keep reading through a restart:
  - **Grace period.** After a restart, clients barge knew may, for one lease, reclaim their opens (CLAIM_PREVIOUS) and delegations.
  - **Reclaimed delegations are granted already recalled.** Granted plainly, one served a file rewritten during the outage stale for 40 s; recalled, the client returns it in 3 ms and reads the new bytes. barge keeps no delegation or revocation table on disk across restarts (`grantRecalled` handles reclaims, and old-boot stateids get `BAD_STATEID`).
  - **Only deny-read opens wait out the grace period.** barge hands out only read delegations, so a deny-read reservation is the only state a reclaim can conflict with. Of 461 logged OPENs, every one denied nothing.
  - **`barge.deny`.** This file records that an earlier instance held a deny-read open; while it exists, every new open waits.

  (P11)
- … have only clients barge knew reclaim, and never wait out a grace period no one needs:
  - Each client that holds state has a record `barge.clients/<md5 of owner>`, named as nfsd names its v4recovery entries.
  - A reclaim from an unrecorded client gets RECLAIM_BAD. Part 11 had let a client reclaim a file it never opened.
  - With no records there is no grace period. Once every recorded client has sent RECLAIM_COMPLETE the grace period ends; with Linux clients that was 68–78 s early.
  - The record is written just before an owner's first open, lock or delegation: a temporary file, fsync, rename, then fsync of the directory. Clients that hold no state write none; barge's own clients read with the anonymous stateid and hold none.
  - Part 12 wrote the record at RECLAIM_COMPLETE, which every kernel client sends. That cost every mount 61–95 ms; completion now takes 4.3–5.4 ms.
  - A failed write refuses the OPEN with SERVERFAULT rather than grant state that a restart would forget.
  - Never clean `barge.clients/`: without it every reclaim is refused.

  (P12 → #6)
- … be told after a restart that reclaim is needed: SEQUENCE carries RESTART_RECLAIM_NEEDED until the client has reclaimed (§18.46.3). This corrects the protocol; it does not cure #7. (`c3bdaf4`)

## Writing from the Mac and Linux

- … create, write, rename, link and delete files, in order to use the NAS as the primary server and not a read cache. Writes require `WRITABLE` (`BARGE_WRITABLE`) in single-export mode, or an export rule with `rw` under `/etc/barge.exports` (`ro` rules refuse mutating operations with `NFS4ERR_ROFS`). Cross-export `RENAME` and `LINK` return `NFS4ERR_XDEV`; `COPY` and `CLONE` check read permissions on the source export and write/`rw` permissions on the destination export. Details:
  - **WRITE and COMMIT.** WRITE asked to be stable fsyncs; on Linux an `UNSTABLE` WRITE starts asynchronous writeback for the written range (`sync_file_range` with `SYNC_FILE_RANGE_WRITE`, using ARM32 EABI `syscall6` argument packing on 32-bit ARM and `syscall4` on 64-bit) so disk flushing overlaps network transfer instead of waiting idle until `COMMIT`. `COMMIT` still fsyncs the whole file. (#30)
  - **A full disk or a quota.** WRITE, COPY and COMMIT answer NOSPC, DQUOT, FBIG or IO for ENOSPC, EDQUOT, EFBIG and EIO, so the client says "No space left on device" where it said "Input/output error" (Mac `dd`) or "Remote I/O error" (Linux `dd`, `cp`), measured on a 48 MiB loop-mounted ext4 from laptop-mbp and the Mac. A failed fsync is an error, never OK. Any failed write, copy or sync also moves the write verifier on (its boot half stays), as nfsd's `nfsd_reset_write_verifier` does, so a client resends UNSTABLE data that may not have reached the disk instead of trusting its COMMIT. (#15)
  - **OPEN create modes.** OPEN creates files under UNCHECKED, GUARDED, EXCLUSIVE4 and EXCLUSIVE4_1, keeping the 8-byte exclusive create verifier in `atime`/`mtime` so retries past the slot cache succeed, and checking grace before creating (#19). EXCLUSIVE4_1 is what `O_EXCL` sends at 4.1 and 4.2; without it, `cp` failed with error 524.
  - **umask 0.** barge clears its own umask because the client already applied its own to the mode it sends.
  - **CREATE** makes directories and symlinks.

  (P13, #2 `fc32cfe`)
- … truncate, chmod, `touch` and `cp -p`, in order to keep tools that set attributes working as they did on nfsd: 823 SETATTRs had come from the v3 clients since the NAS last booted. SETATTR sets size, mode, owner, group, and the access and modify times. Two details made it work in practice:
  - **barge advertises the two `*_set` time attributes.** The Linux client strips any attribute the server does not advertise, so `touch` silently changed nothing.
  - **barge accepts `hidden = false`.** The Mac sends barge's own answer back on every create, and refusing it failed every Mac create with EIO.

  (#3, `045597c`, `c2b5aab`)
- … squash clients per share (or server-wide `SQUASH`, `501:1000`, in single-export mode), in order to share owners across clients without flattening `backups` or `private` to the media user. With `/etc/barge.exports`, each host rule sets `all_squash` (`anonuid`/`anongid`, defaulting to `65534:65534`) or `no_all_squash` (barge's own IDs). Mutating operations and permission checks run with the matched export+host's squashed IDs on the worker thread, so kernel permission checks follow that identity. Two cases are widened, because otherwise a squashed user cannot finish what it starts:
  - **chmod and utimes on another uid's file.** When the kernel refuses one for want of ownership, it runs again with barge's ids, provided the squashed user may write the file. Before, `copyfile` and `dot_clean -m` merged nothing on files another uid made.
  - **Owner and group the client asks for.** On a squashed export these become the squashed ids, numbers and `user@domain` names alike. A Mac `mv` across filesystems sets owner 501, group 20 (or `user@domain`), and got EPERM where nfsd had accepted it. Asking for the ids a file already has changes nothing.
  - **Still refused:** chown is never retried with barge's ids, so taking a file from another uid stays EPERM, as with nfsd. Under `no_all_squash` (or without SQUASH), barge's own ids (root on the NAS) apply the owner and group as asked.

  During the single-export cutover (`#2`), `private` and `backups` were moved to group 1000 with `g+rwX` (old modes saved under `/root`) so `501:1000` could reach them; with `/etc/barge.exports`, `backups` (`1001`) and `private` (`1002`) can again use separate squash UIDs. (#2 → #3 → #27, `f935b0c`, `faea9a6`, `24af8b6`, `0e41337`)
- … keep unpermitted hosts, and clients that skip ACCESS, out of shares and files they should not reach:
  - **Host allowlists:** Single-export mode uses `BARGE_CLIENTS` (comma-separated IPv4/CIDR, or unset/`0` to accept all) at TCP accept. Multi-export mode uses per-export host rules (`IPv4`, `IPv4/CIDR`, or `*`, narrowest CIDR match wins); unlisted hosts get `NFS4ERR_ACCESS` on `PUTFH`/`LOOKUP` and omit the share from pseudo-root `READDIR`, while the union of all export hosts gates TCP accept (any `*` admits all peers to TCP while keeping restricted exports isolated). An install preserves `/etc/conf.d/barge` and `/etc/barge.exports`.
  - **The mode on every read path.** LOOKUP and LOOKUPP need search on the directory, READDIR read on it, and a file's named attributes are as readable as the file, by the matched rule's squash user's class of the mode, as nfsd_permission asks. READ, READ_PLUS, SEEK and the COPY and CLONE source need read on the file, ALLOCATE, DEALLOCATE and the CLONE target write, with any stateid; as nfsd asks these with `NFSD_MAY_OWNER_OVERRIDE`, the file's owner passes whatever the mode (a file created with mode 0, or chmod'ed to 0 after its OPEN, still reads and writes), and for anyone else execute is as good as read. GETATTR asks nothing, as with nfsd: handles are signed, so a client only holds handles a LOOKUP or READDIR gave it. From the Mac against laptop-mbp, with SQUASH 501:1000, tender read another user's 0600 file and listed a 0700 directory before; now both are NFS4ERR_ACCESS, and the group-1000 share still reads, writes and keeps named attributes from the Mac (`namedattr`) and Linux.
  - **Special stateids** (§8.2.3): READ, READ_PLUS, SEEK and the COPY source treat them as nfsd's `check_special_stateids` does. The anonymous stateid is refused by a deny-read open (SHARE_DENIED) and waits out a grace period that protects reclaimed deny reservations (GRACE); the bypass stateid reads past both.
  - **Session ids** are the clientid and eight random bytes. They were the clientid and a counter, and BIND_CONN_TO_SESSION and SEQUENCE trust the id alone (AUTH_SYS offers nothing to check it against), so any host could take another client's back channel.

  (#14 → #27)
- … lock byte ranges and keep many files open, in order that databases, mail and media scanners run on the share:
  - LOCK, LOCKT and LOCKU, OPEN_DOWNGRADE, TEST_STATEID and FREE_STATEID.
  - OPEN advertises POSIX locking; without it Linux refuses `fcntl` locks with ENOLCK.
  - READ, WRITE and COPY accept a lock stateid, which Linux sends once a process locks. When WRITE refused it, the client looped on TEST_STATEID until laptop-asus's hung-task panic rebooted it.
  - The open table holds 1,024 opens. A Linux client holds one per file per process, and a media scan opens many.
  - The locks are barge's own: they order NFS clients, not processes on the NAS. A blocking lock is polled by the client.

  (#2 `fc32cfe`, `882f4c0`)

## Keeping Mac metadata

- … keep a Mac file's extended attributes (Finder tags, quarantine, provenance) in the file itself, in order to stop the `._` AppleDouble files that made the Mac slow on many small files:
  - **How it works.** A Mac mounted with `namedattr` stores them as named attributes (OPENATTR, RFC 8881 §5.3), and barge keeps those as the file's `user.*` xattrs.
  - **The attribute directory is NF4ATTRDIR (8).** Until this was fixed, barge typed it 4 (NF4CHR). The Mac then wrote and read single attributes, but `xattr -l` listed nothing and `xattr -d` failed with "No such xattr", because it never sent READDIR or REMOVE to a directory of that type. Checked with `xattr -w/-l/-p/-d`, `ls -l@` and `cp -p` on a file and a directory against a test barge on the NAS.
    What it costs on `ls -l` of 200 files the Mac wrote, each with `com.apple.provenance` (single runs, Mac vers=4.1 `namedattr`):

    | attribute directory | first `ls -l` | `ls -l` again |
    |---|---|---|
    | 4 (NF4CHR) | 404 compounds, 2.2 s | 404 compounds, 2.9 s |
    | 8 (NF4ATTRDIR) | 603 compounds, 4.4 s | 3 compounds, 0.11 s |

    Typed 4, the Mac looked up every file's attributes twice on every listing and kept nothing. Typed 8, it lists each attribute directory once (an OPENATTR and a READDIR per file) and answers the next `ls -l` from its cache. The 2.1 s "after" below was measured with 4.
  - **Why the `._` files were slow.** Every new file got one for `com.apple.provenance`, and `ls -l` opened, locked and read each one: 860 requests for 50 files.
  - **Measured at the cutover, 200 files:**

    | | before | after | kernel nfsd |
    |---|---|---|---|
    | `ls -l` | 18.9 s | 2.1 s | 1.1 s |
    | create | 40.2 s | 28.7 s | 44.0 s |
    | `rm` | 19.5 s | 7.2 s | 23.5 s |

  - **VERIFY and NVERIFY.** The Mac puts an NVERIFY in every named-attribute read and spent a second round trip whenever it got NOTSUPP.
  - **Size limit.** ext4 holds about 4 KB of attributes per file; a larger value fails with NOSPC, which the owner accepted ("failing is ok"). Existing `._` files fold in with `dot_clean -m`.

  (`0bc5b12`, `868ae93`, `eca3578`)

## Copying without moving the bytes, and the rest of NFSv4.2

- … copy a file on the NAS without its bytes crossing the network, as GNU `cp` does on a 4.2 mount. COPY (RFC 7862 §15.2) runs inside barge through `copy_file_range`. How it behaves, and why:
  - **4 MiB per operation.** One COPY never holds a slot or thread for long; the client asks again for the rest.
  - **The reply says UNSTABLE.** The client's COMMIT in the same compound makes the copy durable, as with nfsd.
  - **Large files.** A 128 MiB `cp` takes 3.76 s as 32 COPYs at 4.2, against 4.91 s as 128 WRITEs at 4.1.
  - **Small files.** The fsync behind each COMMIT is the floor: 36–38 ms per file, against 1.61 ms with the COMMIT removed.

  (P13)
- … use sparse files, preallocation and hole-aware copies from a Linux 4.2 mount, in order to stop paying a refused round trip per `lseek`, `fallocate` and `cp` and to keep holes when copying. Each operation and the filesystem call behind it:

  | operation | how barge does it |
  |---|---|
  | SEEK | `SEEK_DATA` / `SEEK_HOLE` |
  | ALLOCATE / DEALLOCATE | `fallocate`, with hole punching |
  | READ_PLUS | one DATA or HOLE segment per reply |
  | CLONE | native reflink, where the filesystem has it (see *Known limits*) |

  (#4)

## Running it on the NAS

- … run barge as the NAS's NFS service, in order that it starts at boot and keeps its state apart from its binary. barge runs under OpenRC on port 2049, with its settings in `/etc/conf.d/barge` and optional `/etc/barge.exports` (see [nas/openrc/README.md](../nas/openrc/README.md)). The init script reads `/etc/conf.d/barge` itself: OpenRC resolves `/etc/init.d/barge`, a link into the current release, and looked for `conf.d` beside the release, so until `604e174` every setting was the script's default, which matched the file except for CLIENTS. Its state is in `/var/lib/barge`: key, records and deny file. It logs to `/var/log/barge.log`. (#2, #27, `b53b1ac`, `604e174`)
- … turn the per-operation log on and off without a restart, in order to diagnose a live problem without starting a grace period. The log is off on the NAS because it would fill the small root filesystem; `kill -USR1` toggles it. (`fc32cfe`, `24af8b6`)
- … switch delegations off with DELEGATIONS=0, in order to rule them out while diagnosing. Added during #7; turning them off does not cure #7. (`c3bdaf4`)
- … move from kernel nfsd to barge, and back, without rebooting a client. Order matters because laptop-asus sets `kernel.hung_task_panic=1`: a hard mount stalled for 120 s reboots it. So `nas/openrc/cutover.sh` first stops laptop-asus's NFS consumers and unmounts its shares, then stops nfsd, and only then starts barge. It ends with the Mac remount and rollback steps. (`4744b18`)

## Maintaining barge

- … find code by what it does, in order to change one concern without reading 4,000 lines:
  - **Source.** The single `main.zig` was split into transport, RPC, XDR, export and one module per NFS concern under `src/nfs/`.
  - **Tools.** Scripts are grouped by topic under `tools/`, each finding its helpers by its own path.

  (#1 `0ef82fa`)
- … have every commit to `main` tested, built and installed on the NAS without my hands, in order that the NAS never runs code that failed its tests or came from somewhere else. CI runs these steps:
  1. The installer tests, on laptop-mbp.
  2. `zig fmt --check` and `zig build test`.
  3. A cross-build for `arm-linux-musleabi`.
  4. A provenance record: commit, SHA-256, Zig 0.17.1, target and CPU.
  5. The install itself. It waits for the NAS (`ssh -o ConnectTimeout=10`) and retries transient SSH connection drops with backoff over two minutes (starting from a fresh stage and exiting cleanly with `Already installed` if this sequence and SHA are already live), while failing at once on validation errors. Each release goes into its own immutable directory under atomic `current` and `previous` symlinks, behind a lock and a sequence number that rejects stale runs. Existing configuration and state are left untouched.

  The install never restarts the service: activation is a supervised `rc-service barge restart` with the Macs unmounted first. (#7, #8, #20, `c3bdaf4`, `62a9e13`)
- … test protocol behaviour without a network or a NAS, in order to catch regressions on every commit. `zig build test` drives `compound()` against a temporary directory. CI runs it on macOS, so delegations, kernel handles, squash, xattrs, allocation, CLONE and `copy_file_range` are covered only by the probes, on Linux or the NAS. `zig build test-build -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a` builds the same tests to run on the NAS, the back-channel ones included. (`src/tests.zig`)
- … reproduce each measurement and edge case on demand, in order to check a claim before relying on it:
  - **Probes and benchmarks.** Grouped by topic in [tools](../tools/README.md). The `tools/protocol/*acceptance.py` probes need a disposable export.
  - **Tutorial trees.** Branch `part-13` holds the tutorial's own tree for each of Parts 6–13. Main carries the exercises and the production work on top.

  (P1–P13, #1, #21)

## Known limits

| Need | Current limit |
|---|---|
| Restart while a Mac has a file open (#7) | After a restart, macOS 27's NFSv4.1 client can loop until it reboots or is force-unmounted: its reclaim OPEN gets NO_GRACE and its READ gets BAD_STATEID (as against Linux kernel nfsd). A delegation revoked while away (#18) now gets DELEG_REVOKED instead of BAD_STATEID, so reads return EIO and unmount succeeds cleanly (cached opens keep getting EIO until unmount because macOS receives no `0x40` and sends no `DELEGRETURN`). A Mac that only slept keeps its state: a courtesy client that holds opens is kept until another client needs what it holds. Unmount the Macs before restarting barge; CI installs but never restarts. Analysis: [macos-recovery.md](macos-recovery.md) |
| Access control | RPC credentials are parsed and not used: every request runs as the matched export rule's squashed identity (`all_squash`, default `65534:65534` if `anonuid`/`anongid` omitted), or barge's own ids under `no_all_squash` / unset `SQUASH`, which read whatever a mode bit lets anyone read. Host allowlists are per-export IPv4/`CIDR`/`*` rules (narrowest match wins; unlisted hosts get `NFS4ERR_ACCESS` and omit the share from pseudo-root `READDIR`, while the union gates TCP accept); a permitted host is trusted as a whole, as `AUTH_SYS` hosts are under nfsd, with no Kerberos (#14, #27) |
| Several connections per client (`nconnect`) | The back channel is the connection most recently bound for it. Linux offers only its first connection for the back channel, so nconnect works; a client offering several gets no fallback when the newest closes (CB_PATH_DOWN instead), where nfsd falls back to an older one |
| Finder "Connect to Server" (`nfs://`) | Fails with -5014, since there is no mountd or rpcbind; mount with `mount_nfs -o vers=4.1,namedattr` |
| xattrs from Linux | The RFC 8276 xattr operations answer NFS4ERR_NOTSUPP; only the Mac's named attributes work |
| Locks right after a restart | A new LOCK gets GRACE until the grace period ends: at the last recorded client's RECLAIM_COMPLETE, or one lease after start if a recorded client stays away. OPEN is allowed earlier. nfsd does the same for LOCK and also refuses OPEN, and RFC 8881 §8.4.2.1 allows it. Linux retries with backoff up to 15 s and macOS every 2 s, so the lock call waits rather than fails |
| A Mac that reconnects | Gets no back channel on the new connection, so no further delegations until it makes a new session, and a recall for it is revoked on the spot (parked `.revoked` without `CB_PATH_DOWN` or `0x40`, answering `DELEG_REVOKED`). Telling it (`CB_PATH_DOWN` or `0x40`) would start a full recovery (#18) |
| Reflink on the NAS | The export is ext4, so CLONE is NOTSUPP and every `cp` spends one refused CLONE before COPY |
| READ_PLUS | Checked on the wire only; no kernel client has used it yet |
| Older and secured clients | No NFSv4.0 (MINOR_VERS_MISMATCH), no Kerberos; under `no_all_squash` (or unset SQUASH), owners must be numeric (`user@domain` gets BADOWNER) |
| A Mac-hosted barge | Delegations, kernel handles, squash, allocation and CLONE need Linux; a macOS build serves without them |
| `dot_clean -m` on `private` | Four files still fail with EPERM. The failing run sent barge no named-attribute operation, and nothing has been re-run on a fresh `namedattr` mount; the evidence to collect is in #22 |

## Evidence

Checked on 2026-11-10 against these sources:

- the source at `faea9a6`;
- the 99 commits on `main` and the merged branches;
- issues #1–#9 and PRs #10–#13 on Forgejo;
- the Claude Code, Codex and pi sessions that built barge and its clients;
- the tutorial in `~/projects/lathe-tutorials/nas-nfs-server-zig/`.

Brought up to `aa915ce` on 2026-11-11 against the 32 commits `faea9a6..aa915ce` (131 on `main` in all) and PRs #16–#29.

Source by topic:

- [startup and arguments](../src/main.zig)
- [who may connect](../src/allow.zig)
- [transport and sendfile](../src/transport.zig)
- [handles and squash](../src/export.zig)
- [exports table and pseudo-root](../src/exports.zig)
- [compound dispatch](../src/nfs/compound.zig)
- [clients, sessions, courtesy](../src/nfs/clients.zig)
- [opens](../src/nfs/opens.zig)
- [locks](../src/nfs/locks.zig)
- [delegations](../src/nfs/delegations.zig)
- [READ, WRITE, COPY, SETATTR](../src/nfs/files.zig)
- [NFSv4.2 extras](../src/nfs/extended.zig)
- [named attributes](../src/nfs/named.zig)
- [recovery](../src/nfs/recovery.zig)
- [NAS service](../nas/openrc/README.md)
- [CI](../.forgejo/workflows/ci.yml)
