# barge features

barge serves the owner of a small NAS: a WD EX2 with one ARMv7 core and 512 MB of RAM, running Alpine on a self-built 6.12 kernel. The owner reads and writes it from three kinds of client: a Mac (macOS 27, NFSv4.1), Linux machines (kernels 6.17 and 6.18, NFSv4.2), and the owner's own NFSv4.2 clients (glance, vitrine through tender, a TV file browser). Its stock kernel nfsd served NFSv3 only, with a 64 KiB `max_block_size`. The founding request (lathe-tutorials#54 (lathe-tutorials#54)) asked for "parallel reads, latest version of protocol and large blocks". barge was built part by part in the Lathe tutorial *nas-nfs-server-zig* (Parts 1–13, verified at NFSv4.2 on 2026-11-09). It has served the NAS on port 2049 in place of kernel nfsd since 2026-11-09 (#2). The same person maintains it as a developer.

**What barge must do is in [openspec/specs](../openspec/specs/)**, one spec per capability, each requirement with its scenarios. This file holds what the specs cannot: why each behaviour exists, what it was measured to do, and where it came from. A section names the specs it explains and does not restate them; when the two disagree, the spec states the intended behaviour and this file is wrong.

Every line below completes the sentence **"As a user I want to …"**; under *Maintaining barge* it is **"As a developer I want to …"**. Each line ends with its origin:

- a tutorial part (`P<n>`);
- an exercise (`ex<n>-<m>`, 1-based like the repository's branches);
- an issue on [https://github.com/artmsh/barge](https://github.com/artmsh/barge/issues) (`#n`);
- or a commit.

A chain such as `P6 → ex7-1 → #9` means each step replaced the one before; the line describes the last. Measurements name the client and host they come from. Known limits are listed separately at the end, so a wanted outcome is not mistaken for a guarantee. Main reaches the NAS in two steps: CI installs every commit that passes, and only a deliberate service restart activates it (see *Running it on the NAS*).

## Mounting the NAS

Specs: [mount-and-exports](../openspec/specs/mount-and-exports/spec.md), [file-attributes](../openspec/specs/file-attributes/spec.md), [directory-listing](../openspec/specs/directory-listing/spec.md).

- … mount the NAS from Linux with `vers=4.2` and from the Mac with `vers=4.1`, with nothing but one TCP port, in order to leave kernel nfsd's NFSv3 and 64 KiB blocks behind with a server that is an ordinary program. NFSv4.1 needs no rpcbind or mountd, which is what lets barge be a plain process. macOS `mount_nfs` refuses `vers=4.2`, so the Mac reaches 4.2 only through barge's own clients. The 1024-byte client-owner limit exists because macOS 27 sends 151 bytes, and a 128-byte limit failed every Mac mount with EIO. (P1, P13, `aee1177`, `f767d48`)
- … mount shares either below one exported tree or from an `/etc/exports`-syntax table behind an NFSv4 pseudo-root, in order to give `backups`, `private` and the media shares their own permissions again. Single-tree mode was the shortcut taken at cutover; the exports table restored per-share rules with pseudo-root browsing, nested sub-exports (`Media/icloud`) and host-specific visibility. (`#2` → `#27`, `fc32cfe`)
- … see true sizes, free space, times and link counts in `ls -l`, `df` and Finder. The Mac asks for 45 attributes at mount. Each fix had a visible cause: `df` showed 0 before the free-space attributes (ex2-1, dropped in the Part 13 merge, restored in `fc32cfe`); `ls -l` printed `total 2806883712` before `space_used` was counted per object (`45b7368`); and before `change` followed the ctime, a Mac served the old bytes for 70 s after a chmod, ln, rm or rename, where it now sees them within 10 s (P2, `169b7b1`).
- … list directories that are being changed and paths of any length. When barge counted cookie positions itself, an `rm -r` that removed what it was listing made the next READDIR skip entries; the cookie is now the entry's own `d_off` on Linux (`fc32cfe`), and a named attribute's comes from its name, as those were still counted (dk 2088). An entry barge could not describe used to be dropped silently, which cost vitrine 149 photos whose paths exceeded the old 128-byte handle; since Part 10 a handle carries no path at all. (`310a0e8`, `592c604`, P10)

## Reading fast

Spec: [read-path](../openspec/specs/read-path/spec.md).

- … read a file in as few round trips as the client allows, in order to load a 457 KB photo in one READ instead of nfsd's seven at 64 KiB. barge grants up to 1 MiB + 4 KiB per request and reply and reports a fixed `maxread` of 1 MiB to every session; on the Mac, a server that lowered it to 64 KiB split each 1 MiB block into 16 READs. (P1, P3)
- … have bulk reads run as fast as one core and the wire allow, in order to stream video and copy large files off the NAS:
  - **sendfile** removes one copy. A cold 256 MiB read from the three wired Linux hosts went from 58–64 MB/s to 68–90 MB/s, and a warm one reaches 110.8 MB/s, the gigabit wire. On a Mac build, Darwin's `sendfile` sends the RPC header in the same call. (P5, ex5-1)
  - **Files over 2 GiB.** barge opens by handle with a raw syscall, which gets no `O_LARGEFILE` from libc, so the NAS's 32-bit kernel refused to open such a file (READ answered NOENT) and stopped writes at 2^31−1 (FBIG). Checked on the NAS from nixos-vm with 32 MiB written across 4 GiB: the client, the NAS disk and a fresh mount read back the same MD5. (#31)
  - **A file that shrinks mid-send** closes the connection rather than padding with zeros, and gives the slot back so that the client's retry really runs. (ex5-2, `8dbd508`)
  - **Workers** overlap waiting, not computing. On one core, 1, 2, 4 and 8 workers read at the same speed: 3.2–3.6 s of kernel time against at most 0.13 s in user space. (P4)
  - **One stalled client costs the others nothing.** All connections share a few 2 MiB buffers, because the NAS has no memory for one each. A buffer used to be held until its reply had left, so a laptop that fell asleep in the middle of a read stopped the server for everyone. Now short messages, a bulk READ's header among them, do without; whoever holds one and stops is closed after 10 s; and one address cannot hold them all. 1 MiB READs in the test guest are as fast as before: with 4 at once 5.6 against 5.1 GiB/s as 64-bit ARM, and 0.43 GiB/s both ways as the emulated NAS build. (dk 2088)
- … get small files and metadata in milliseconds, in order that browsing a folder is not paced by the network stack. Without `TCP_NODELAY`, a READ sent as header plus `sendfile` met Nagle and delayed ACK, and each small file took 46.9 ms; with it, 5.35 ms, as nfsd sets too. (P13)
- … read many small files in one round trip, the vNFS way ([Chen et al., 2017](https://dl.acm.org/doi/10.1145/3116213)), in order that a client which batches is not held to one file per round trip. With 63 files per compound, `vread.py` reads 1,000 1 KiB files at 0.62 ms each, against 5.35 ms through the kernel client. Kernel clients ask for 8 operations per compound and do not batch, so this serves barge's own clients. (P13)

## Seeing changes made on the NAS

Specs: [delegations](../openspec/specs/delegations/spec.md), [file-handles](../openspec/specs/file-handles/spec.md).

- … reopen and reread a file without asking the server again, in order that tools which open the same file repeatedly cost nothing on the wire. From laptop-mbp, 1,000 open/read/close cycles cost 2.5–3.3 ms each and 2,017 compounds without a delegation, and 25 µs each and 19 compounds with one. A write open never gets one, and neither does a read open of a file that any open has for writing, the one an OPEN upgrades included: a Mac uses one open owner for all its processes, so its reader and writer of the same `._` file share an open, and a delegation granted on such an upgraded open ended a Mac without `namedattr` in an NFS4ERR_OPENMODE loop. (P8, `fc32cfe`, dk 1879)
- … see a file the NAS changes under me (its shell, rsync, the torrent client) and not a cached copy. Before kernel read leases guarded each delegation, a delegation left the client stale for 60 s after such a change; now the writer waits 2–9 ms for the recall. The client holding the delegation changes the file through barge without recalling it, as nfsd's `lm_breaker_owns_lease` arranges: before, its own WRITE broke barge's lease and barge recalled the delegation from the client that was writing, and each of two runs of the dk 1879 load (one Mac, 60 s, six writers and two readers on the same files) hung its processes in `open()`. With the guard lifted for the holder's change (since dk 1931 only for a change that writes or truncates the file, the only kind that breaks a lease), five runs in a row left nothing stuck and recalled nothing, over 3,242 delegations; an append from the NAS shell still recalled one, and the Mac returned it 7 ms later. Another client's change to a delegated file waits for the recall, also a RENAME or a chmod that breaks no lease, as nfsd breaks delegations in `notify_change` and `vfs_rename`; after such a recall the file gets no new delegation for 60 s, as nfsd's `block_delegations` holds one off for 30–60 s, so that a client that keeps reopening it cannot hold off a `mv` for good. 60 s and not 30, because from its fourth DELAY a Mac waits 30 s between retries (xnu `nfs_socket.c`), and a 30 s hold-off could lapse just before each one. COMMIT recalls nothing, and a REMOVE, RENAME or LINK the directory's mode refuses a squashed client is refused before it recalls anything (dk 1931). An OPEN for writing waits as well, as nfsd's does, since a reader that holds a delegation relies on there being no writer; before, only the first WRITE waited, and an OPEN with deny READ was refused for as long as the delegation stood (dk 2088). ([delegations](../openspec/specs/delegations/spec.md), dk 1879) Design choices and their reasons:
  - **The lease break arrives as real-time signal 34 through a signalfd**, because Zig's `Io.Threaded` owns SIGIO and SIGIO does not queue.
  - **Callbacks carry AUTH_SYS**, because Linux refused an AUTH_NONE callback; the local writer then blocked 46.4 s and the client stayed stale.
  - **The connection's own thread writes the callback, without the server lock**, because a client that stops reading its connection keeps that write waiting. Under the lock, one such client stopped barge for all the others. (dk 2088)
  - **A recall unanswered after one lease is revoked**, which releases any blocked writer. The revoked delegation is kept and reported (`0x40`, `DELEG_REVOKED`) so that the client learns its cache is stale instead of getting BAD_STATEID. (P8, #5, #18)
- … keep seeing NAS changes after my client's TCP connection drops (a Wi-Fi roam, a NAT or firewall timeout, a reset), in order that a reconnect does not leave me reading an old copy. Before, the recall was revoked on the spot without telling the client: from laptop-mbp (Linux 6.17, `vers=4.2`), with the connection killed by `ss -K` and a line then appended on the NAS, the writer went through in 1 ms, the client read the old content for the rest of the run, and its DELEGRETURN at unmount got BAD_STATEID. With CB_PATH_DOWN and BIND_CONN_TO_SESSION, the same run made the writer wait 4.1 s, until the client's next request, and the client read the new content. A server cannot open the connection itself, so an idle client costs more: at the production lease of 90 s, with no reads, the writer waited 48.3 s, past the kernel's 45 s `lease-break-time`, and the client read the old content until its renewal reconnected it about 48 s after the drop. nfsd keeps the lease until the delegation comes back (`fl_break_time = 0`), so its writer can wait a whole lease. Design choices and their reasons:
  - **The first recall goes 20 ms after BIND_CONN_TO_SESSION, not with it.** Linux drains its callback slot table while BIND_CONN is out and answers any callback NFS4ERR_DELAY (`callback_proc.c`). Sent at once, the recall got DELAY, and the writer waited 14.7 s, until the client's renew daemon returned the unused delegation.
  - **A DELAY retry keeps the CB_SEQUENCE id when CB_SEQUENCE did not succeed**, because a failed CB_SEQUENCE leaves the slot unchanged (RFC 8881 §20.9.3); one id further would be SEQ_MISORDERED for good.
  - **Macs are never sent `CB_PATH_DOWN` or `0x40`.** macOS sends no BIND_CONN_TO_SESSION and turns unexpected SEQUENCE status flags into a full state recovery (`nfs41_sequence_get` maps them to SEQSTATUSERR), the path #7 loops in. barge recognises a Mac by its EXCHANGE_ID implementation domain, `apple.com`.

  (`bbc9d0c`, #18)
- … see a file replaced by rename (rsync's write-then-rename, `mv new.tmp file`) or deleted. A rename or unlink does not break a lease on the NAS's kernel; `F_SETDELEG` arrives only in 6.19. Before inode watching, the client read the old file at 0, 5 and 30 s in 4 of 7 runs, and the kernel logged `fileid changed`; now the recall comes in 1–3 ms. Watching inodes rather than directories keeps a folder of 4,000 files from waking barge. (P9)
- … keep a handle valid when a folder above the file is renamed, and see hard links as one file, in order that `mv photos photos-2025` neither breaks open files nor slows the unmount. With path handles, that folder rename left two delegations on one inode, and the unmount took 10.26 s after ten CLIENTID_BUSY answers; with kernel handles it takes 0.018 s. The handle is signed as nfsd's `sign_fh` signs it. The fileid stays `st_ino` because the owner rejected a hashed fileid as "not acceptable": it breaks `du`, `cp -a` and `rsync -H`. The cost is that barge must run as root, since `open_by_handle_at` needs CAP_DAC_READ_SEARCH, and that a handle has one byte for its export: a number, kept per path in `barge.numbers` since dk 2088. Before, it was the export's line in the table, so a reordered table put a client's handle of one export under another's rules. The recall on folder rename that ex9-1 built for path handles was merged without its code, because a kernel handle survives the rename. (P2 → `310a0e8` → P9 → P10, `2c74c8f`, `#27` → dk 2088)

## Staying correct when clients retry, vanish or multiply

Specs: [client-state](../openspec/specs/client-state/spec.md), [locking](../openspec/specs/locking/spec.md).

- … have a retransmitted request answered from cache rather than run twice. The Mac resends on the same slot and sequence after a reconnect; without a cache that leaks an open, answers CLOSE with BAD_STATEID and reads the disk again. A compound that aborted after SEQUENCE without a reply used to jam its slot for good (fixed in Parts 4–11 on 2026-11-04). (P4, ex4-1, ex6-1)
- … mount the NAS from several machines, and several times from one Mac, at once. Before Part 6, one session served everyone, and two Linux readers evicted each other: 30,167 CREATE_SESSIONs, and 1 MB/s for one of them. Part 6 kept eight records, but macOS takes a new client id for every mount and sends no DESTROY_CLIENTID at unmount, so four Mac mounts filled the table and `mount_nfs` failed with EIO. Raising the limit to 64 moved the server state to the heap and gave I/O threads 1 MiB stacks, because the NAS's 32-bit address space ran out near 37 connections; the NAS held 64 sessions in about 154 MiB. (P6 → ex7-1 → #9)
- … have a client that vanished release what it held, while one that only paused keeps everything. Part 7 released a client at the first expiry, and with a 3 s lease a paused reader recovered only by reopening its file; courtesy (RFC 8881 §8.4.3) fixed that. Ten leases was the release limit for every courtesy client until a Mac asleep longer than 15 minutes with a file open came back to BADSESSION and looped on reclaim (#7), so a client that holds opens or delegations now waits until someone needs what it holds, as nfsd's reaper keeps such a client until its client count or memory runs short. The conflict-driven release follows nfsd's `lm_lock_expirable` and `nfs4_resolve_deny_conflicts_locked`, and the table-full release follows the order of nfsd's shrinker. An EXCHANGE_ID with another verifier used to release everything at once; since the owner string is no secret, it now waits for the CREATE_SESSION that confirms the restart (dk 2088). (P7 → ex7-1)
- … unmount promptly. When each OPEN made a new open instead of upgrading the existing one, the Linux client forgot one after a restart, and its unmount retried DESTROY_CLIENTID ten times over 10.46 s; now it takes 0.19 s. (P11 `325fa94`)
- … keep using and closing a file removed while open, without PUTFH answering STALE. Each open file holds one reference-counted `O_PATH` descriptor on Linux, shared across opens of the same inode, which is what keeps the inode reachable by handle after its last link goes; the descriptor budget is why barge raises `RLIMIT_NOFILE` at start. (#23)
- … lock byte ranges and keep many files open, in order that databases, mail and media scanners run on the share. Without the POSIX lock flag on OPEN, Linux refuses `fcntl` locks with ENOLCK. When WRITE refused the lock stateid that Linux sends once a process locks, the client looped on TEST_STATEID until laptop-asus's hung-task panic rebooted it. The open table holds 1,024 opens because a Linux client holds one per file per process, and a media scan opens many. (#2 `fc32cfe`, `882f4c0`)

## Surviving a restart

Spec: [restart-recovery](../openspec/specs/restart-recovery/spec.md).

- … keep my handles valid across restarts, in order that open files and mounts outlive a new binary. Losing `barge.key` makes every client's handles STALE. (P10, P11, `fddc0e0`)
- … never have a restart taken for the instance before it, in order that the client resends the writes the old one may have lost. The write verifier, client ids and stateids carry the start time, which a restart within the same second, or after the clock was set back, used to repeat; `barge.boot` keeps the last one, so that each is larger. (dk 2088)
- … have a restarted barge accept connections at once. Zig's `reuse_address` sets both `SO_REUSEADDR` and `SO_REUSEPORT`, and two barges on one port would then split a mount between them; without the flag at all, the restart met AddressInUse while old connections sat in TIME_WAIT, and a client's read waited 246.8 s. (P1 → P11)
- … keep reading through a restart. A reclaimed delegation granted plainly served a file rewritten during the outage stale for 40 s; granted with the recall flag set, the client returns it in 3 ms and reads the new bytes. Only deny-read opens wait out the grace period, because barge hands out only read delegations and a deny-read reservation is then the only state a reclaim can conflict with; of 461 logged OPENs, every one denied nothing. (P11)
- … have only clients barge knew reclaim, and never wait out a grace period no one needs. Part 11 had let a client reclaim a file it never opened. The records are named as nfsd names its v4recovery entries. Ending grace once every recorded client has sent RECLAIM_COMPLETE ended it 68–78 s early with Linux clients. Part 12 wrote the record at RECLAIM_COMPLETE, which every kernel client sends, and that cost every mount 61–95 ms; writing it before the first open or lock brought completion to 4.3–5.4 ms, and clients that hold no state, such as barge's own anonymous-stateid readers, write none. Never clean `barge.clients/`: without it every reclaim is refused. (P12 → #6)
- … be told after a restart that reclaim is needed. `RESTART_RECLAIM_NEEDED` (§18.46.3) corrects the protocol; it does not cure #7. (`c3bdaf4`)

## Writing from the Mac and Linux

Specs: [write-path](../openspec/specs/write-path/spec.md), [file-attributes](../openspec/specs/file-attributes/spec.md), [access-control](../openspec/specs/access-control/spec.md).

- … create, write, rename, link and delete files, in order to use the NAS as the primary server and not a read cache:
  - **Writeback on UNSTABLE WRITE** overlaps disk flushing with the network transfer instead of waiting idle until COMMIT. On 32-bit ARM, `sync_file_range` needs EABI `syscall6` argument packing. (#30)
  - **Error mapping.** The client used to say "Input/output error" (Mac `dd`) or "Remote I/O error" (Linux `dd`, `cp`) for a full disk; it now says "No space left on device", measured on a 48 MiB loop-mounted ext4 from laptop-mbp and the Mac. The verifier moves on a failed write, as nfsd's `nfsd_reset_write_verifier` does, so that data that may not have reached the disk is resent. (#15)
  - **EXCLUSIVE4_1** is what `O_EXCL` sends at 4.1 and 4.2; without it, `cp` failed with error 524. (#19)
  - **umask 0**, because the client already applied its own umask to the mode it sends.
  - **Writes with the anonymous or bypass stateid**, because the Mac sends the data it still has cached after its last CLOSE with the bypass value. Answered BAD_STATEID, it ran full state recovery, its reclaim got NO_GRACE, and the same WRITE failed again until its processes hung. RFC 8881 §8.2.3 treats that value on WRITE as the anonymous one, as nfsd does; the mode, a deny-write open and grace still apply ([access-control](../openspec/specs/access-control/spec.md)). (dk 1879)

  (P13, #2 `fc32cfe`, #27)
- … truncate, chmod, `touch` and `cp -p`, in order to keep tools that set attributes working as they did on nfsd: 823 SETATTRs had come from the v3 clients since the NAS last booted. The Linux client strips any attribute the server does not advertise, so `touch` silently changed nothing until the two `*_set` time attributes were advertised. The Mac sends barge's own `hidden = false` back on every create, and refusing it failed every Mac create with EIO. (#3, `045597c`, `c2b5aab`)
- … squash clients per share, in order to share owners across clients without flattening `backups` or `private` to the media user. The binary squashes nobody by default; the NAS service defaults to `501:1000` in single-tree mode. Two widenings let a squashed user finish what it starts: before chmod and utimes were retried with barge's ids, `copyfile` and `dot_clean -m` merged nothing on files another uid made; and a Mac `mv` across filesystems sets owner 501, group 20 (or `user@domain`), which got EPERM where nfsd had accepted it. chown is never widened, so taking a file from another uid stays EPERM, as with nfsd. During the single-export cutover (`#2`), `private` and `backups` were moved to group 1000 with `g+rwX` (old modes saved under `/root`) so `501:1000` could reach them; with `/etc/barge.exports` they can again use separate squash UIDs (`1001`, `1002`). (#2 → #3 → #27, `f935b0c`, `faea9a6`, `24af8b6`, `0e41337`)
- … keep unpermitted hosts, and clients that skip ACCESS, out of shares and files they should not reach. The mode checks follow nfsd_permission, including the owner override and execute-as-read that nfsd grants data operations with `NFSD_MAY_OWNER_OVERRIDE`; GETATTR asks nothing because handles are signed, so a client only holds handles a LOOKUP or READDIR gave it. From the Mac against laptop-mbp, with SQUASH 501:1000, tender read another user's 0600 file and listed a 0700 directory before; now both are NFS4ERR_ACCESS, and the group-1000 share still reads, writes and keeps named attributes from the Mac (`namedattr`) and Linux. Session ids were the clientid and a counter, and since BIND_CONN_TO_SESSION and SEQUENCE trust the id alone (AUTH_SYS offers nothing to check it against), any host could take another client's back channel; the eight random bytes close that. (#14 → #27)

## Keeping Mac metadata

Spec: [named-attributes](../openspec/specs/named-attributes/spec.md).

- … keep a Mac file's extended attributes (Finder tags, quarantine, provenance) in the file itself, in order to stop the `._` AppleDouble files that made the Mac slow on many small files. Every new file got one for `com.apple.provenance`, and `ls -l` opened, locked and read each one: 860 requests for 50 files. Measured at the cutover, 200 files:

  | | before | after | kernel nfsd |
  |---|---|---|---|
  | `ls -l` | 18.9 s | 2.1 s | 1.1 s |
  | create | 40.2 s | 28.7 s | 44.0 s |
  | `rm` | 19.5 s | 7.2 s | 23.5 s |

  The 2.1 s was measured while barge typed the attribute directory 4 (NF4CHR). The Mac then wrote and read single attributes, but `xattr -l` listed nothing and `xattr -d` failed with "No such xattr", because it never sent READDIR or REMOVE to a directory of that type. Typed 8 (NF4ATTRDIR), it lists each attribute directory once and answers the next `ls -l` from its cache (single runs, Mac vers=4.1 `namedattr`, 200 files each with `com.apple.provenance`):

  | attribute directory | first `ls -l` | `ls -l` again |
  |---|---|---|
  | 4 (NF4CHR) | 404 compounds, 2.2 s | 404 compounds, 2.9 s |
  | 8 (NF4ATTRDIR) | 603 compounds, 4.4 s | 3 compounds, 0.11 s |

  The Mac puts an NVERIFY in every named-attribute read and spent a second round trip whenever it got NOTSUPP. ext4 holds about 4 KB of attributes per file, so a larger value fails with NOSPC, which the owner accepted ("failing is ok"); barge caps a value at 64 KiB. Existing `._` files fold in with `dot_clean -m`. (`0bc5b12`, `868ae93`, `eca3578`)

## Copying without moving the bytes, and the rest of NFSv4.2

Spec: [nfsv42-extras](../openspec/specs/nfsv42-extras/spec.md).

- … copy a file on the NAS without its bytes crossing the network, as GNU `cp` does on a 4.2 mount. Each COPY copies at most 4 MiB so that one operation never holds a slot or thread for long; the client asks again for the rest. A 128 MiB `cp` takes 3.76 s as 32 COPYs at 4.2, against 4.91 s as 128 WRITEs at 4.1. For small files the fsync behind each COMMIT is the floor: 36–38 ms per file, against 1.61 ms with the COMMIT removed. (P13)
- … use sparse files, preallocation and hole-aware copies from a Linux 4.2 mount, in order to stop paying a refused round trip per `lseek`, `fallocate` and `cp` and to keep holes when copying. (#4)

## Running it on the NAS

Spec: [nas-service](../openspec/specs/nas-service/spec.md); operations in [nas/openrc/README.md](../nas/openrc/README.md).

- … run barge as the NAS's NFS service, in order that it starts at boot and keeps its state apart from its binary. OpenRC resolves `/etc/init.d/barge` as a link into the current release and looked for `conf.d` beside the release, so until `604e174` every setting was the script's default, which matched the file except for CLIENTS; the script now reads `/etc/conf.d/barge` itself. (#2, #27, `b53b1ac`, `604e174`)
- … turn the per-operation log on and off without a restart, in order to diagnose a live problem without starting a grace period. The log is off on the NAS because it would fill the small root filesystem. (`fc32cfe`, `24af8b6`)
- … switch delegations off, in order to rule them out while diagnosing. Added during #7; turning them off does not cure #7. (`c3bdaf4`)
- … move from kernel nfsd to barge, and back, without rebooting a client. Order matters because laptop-asus sets `kernel.hung_task_panic=1`, and a hard mount stalled for 120 s reboots it. (`4744b18`)

## Maintaining barge

Spec: [delivery](../openspec/specs/delivery/spec.md); source layout, tests and probes in [GUIDE.md](GUIDE.md).

- … find code by what it does, in order to change one concern without reading 4,000 lines. The single `main.zig` was split into transport, RPC, XDR, export and one module per NFS concern, and the scripts were grouped by topic under `tools/`. (#1 `0ef82fa`)
- … have a commit refused before it is `main` when a check fails, in order that `main` is always fit to install. Checked only afterwards, `main` had failed `zig fmt --check` since dk 1931 without anyone seeing it, and a wrong `struct stat` on 64-bit ARM had gone unnoticed because the Linux half was never run by a machine. (dk 2036, dk 2088)
- … have every commit to `main` tested, built and installed on the NAS without my hands, in order that the NAS never runs code that failed its tests or came from somewhere else. The install never restarts the service, because a restart while a Mac holds a file open can loop it (#7); activation is a supervised `rc-service barge restart` with the Macs unmounted first. (#7, #8, #20, `c3bdaf4`, `62a9e13`)

## Known limits

| Need | Current limit |
|---|---|
| Restart while a Mac has a file open (#7) | After a restart, macOS 27's NFSv4.1 client can loop until it reboots or is force-unmounted: its reclaim OPEN gets NO_GRACE and its READ gets BAD_STATEID (as against Linux kernel nfsd). A delegation revoked while away (#18) now gets DELEG_REVOKED instead of BAD_STATEID, so reads return EIO and unmount succeeds cleanly (cached opens keep getting EIO until unmount because macOS receives no `0x40` and sends no `DELEGRETURN`). A Mac that only slept keeps its state. Unmount the Macs before restarting barge; CI installs but never restarts. Analysis: [macos-recovery.md](macos-recovery.md) |
| Access control | RPC credentials are parsed and not used: every request runs as the matched rule's squashed identity, or barge's own ids under `no_all_squash`, which as root read and write every file, as on the NAS itself. Each admitted host is trusted as a whole, as `AUTH_SYS` hosts are under nfsd, with no Kerberos (#14, #27) |
| Several connections per client (`nconnect`) | Linux offers only its first connection for the back channel, so nconnect works; a client offering several gets no fallback when the newest closes (CB_PATH_DOWN instead), where nfsd falls back to an older one |
| Changes within one clock tick | `change` is the ctime, which Linux 6.12 moves once a tick (1 to 10 ms, by the kernel's `CONFIG_HZ`). Of two changes inside one tick the second leaves `change` as it was, so another client that read between them keeps its cache until the next change. nfsd on 6.12 adds an `i_version` that user space cannot read; 6.13 gives files whose times were read a finer ctime (dk 2088) |
| A filesystem mounted below an export | Refused (ACCESS) unless the exports table names it, because a kernel handle does not say which filesystem it is from: ext4 roots all have the same one, and a client that entered a mounted disk was shown the root of the export's own filesystem. A bind mount is refused as well (dk 2088) |
| Upgrading from, or going back to, a barge without `barge.numbers` | Safe while the exports table keeps the order the other version had, since that one numbers by the order; otherwise handles name the wrong exports, so unmount the clients first (dk 2088) |
| Finder "Connect to Server" (`nfs://`) | Fails with -5014, since there is no mountd or rpcbind; mount with `mount_nfs -o vers=4.1,namedattr` |
| xattrs from Linux | The RFC 8276 xattr operations are unsupported; only the Mac's named attributes work |
| Locks right after a restart | A new LOCK waits until grace ends and the client has reclaimed, where OPEN is allowed earlier. nfsd refuses OPEN too, and RFC 8881 §8.4.2.1 allows either. Linux retries with backoff up to 15 s and macOS every 2 s, so the lock call waits rather than fails |
| A Mac that reconnects | Gets no back channel on the new connection, so no further delegations until it makes a new session, and a recall for it is revoked on the spot. Telling it (`CB_PATH_DOWN` or `0x40`) would start a full recovery (#18) |
| Two clients writing one file in turn | Neither gets a delegation, so each asks the server again at every open: an OPEN for writing recalls the other's, and holds off new ones for 60 s (dk 2088) |
| Reflink on the NAS | The export is ext4, so every `cp` spends one refused CLONE before COPY |
| READ_PLUS | Checked on the wire only; no kernel client has used it yet |
| Older and secured clients | No NFSv4.0, no Kerberos; under `no_all_squash`, owners must be numeric |
| A Mac-hosted barge | Delegations, kernel handles, squash, allocation and CLONE need Linux; a macOS build serves without them, counts READDIR cookies itself, and resolves handles by inode number through a 1024-byte path buffer |
| The holder's change window | While the holder's own WRITE, truncation, COPY, CLONE, ALLOCATE or DEALLOCATE runs, barge's lease on the file is lifted, and while any of its changes runs, a NAS notification is taken for the holder's. A NAS process that opens, writes and closes the file entirely inside a lifted window is not seen, nor is a NAS rename, unlink or mode change made inside a running change. A NAS writer still open when the change ends recalls the delegation (dk 1879). After the grant and after each of the holder's changes barge records the inode's times, link count, mode and owner, and a NAS `touch` that leaves all of them unchanged within one tick can still escape detection. A rename has its own notification ([delegations](../openspec/specs/delegations/spec.md), dk 1933) |
| The holder's write-back during its recall | Once the holder writes while its delegation is being recalled, barge lets go of its lease until DELEGRETURN, as nfsd lets the holder past its own pending break: a NAS writer then goes ahead before the holder has returned the delegation. Before, the holder's write got DELAY until the lease break timed out, while its DELEGRETURN waited for that write (dk 1931) |
| Changes in flight | barge tracks at most 256 changes at once, one per file and client, across all clients; past that a change answers DELAY (dk 1931) |
| A Mac reading right after returning its delegation | Once in six runs of the dk 1879 load, a Mac READ or reopen on `._have` used the delegation it had returned a moment before, got BAD_STATEID, and hung its process in a recovery loop. nfsd answers a returned delegation's stateid the same way, so barge does too |
| A `namedattr` run of the dk 1879 load | Not repeated: the Mac kernel panicked four times, each in the macOS NFS client's named-attribute path (an xattr read through the quarantine extension), while another session read an 11.6 GB restore image from an NFS mount of the NAS (dk 1928). A repro in a macOS VM is dk 1932. Named-attribute changes keeping the holder's delegation are covered by the Linux-build tests only |
| `dot_clean -m` on `private` | Four merges failed with EPERM without a named-attribute operation. No AppleDouble files remained under `private/pc` on 2026-12-26 for a fresh-mount retest (dk 32) |

## Evidence

Checked on 2026-11-10 against these sources:

- the source at `faea9a6`;
- the 99 commits on `main` and the merged branches;
- issues #1–#9 and PRs #10–#13 on Forgejo;
- the Claude Code, Codex and pi sessions that built barge and its clients;
- the tutorial in `~/projects/lathe-tutorials/nas-nfs-server-zig/`.

Brought up to `aa915ce` on 2026-11-11 against the 32 commits `faea9a6..aa915ce` (131 on `main` in all) and PRs #16–#29; updated per feature thereafter (#18–#21, #23, #27, #30, #31). On 2026-11-20 every behaviour moved into [openspec/specs](../openspec/specs/) (change `baseline-from-features`), checked requirement by requirement against the source at `c120aa0`; the claims that check found wrong were corrected here at the same time.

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
- [CI](../tools/ci/check.sh) and [install](../tools/ci/install.sh), run by [the main-branch hook](../hooks/ci.conf)
