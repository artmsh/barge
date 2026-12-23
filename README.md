<h1 align="center">barge</h1>
<p align="center">An NFSv4.1/4.2 server in Zig that serves one directory of a small Linux NAS to Linux and macOS clients.</p>
<p align="center">
  <b>Stage:</b> beta · <b>Target:</b> personal, the code of a tutorial · <b>License:</b> <a href="LICENSE">Apache-2.0</a>
  <br>
  <a href="#installation">Installation</a> · <a href="#usage">Usage</a> · <a href="#configuration">Configuration</a> · <a href="openspec/specs/">Specs</a> · <a href="docs/features.md">Features in depth</a> · <a href="docs/GUIDE.md">Developer guide</a>
</p>

```console
$ mkdir -p share mnt && echo 'hello from barge' > share/notes.txt
$ barge 20490 share &
[0] no CLIENTS list: every host that reaches port 20490 may connect
[0] barge: NFSv4.1 and 4.2 on 0.0.0.0:20490, exporting "share" read-only, …
[0] no client from the last instance to wait for: no grace period
…
$ mount_nfs -o vers=4.1,port=20490,rsize=1048576 127.0.0.1:/ mnt
…
[1]     asked:   request 36864 response 1052672 cached 8192 ops 20 slots 64
[1]     granted: request 36864 response 1052672 cached 4096 ops 20 slots 64
…
$ cat mnt/notes.txt
…
[4]   READ "/notes.txt" offset 0 count 1048576 -> 17 bytes from the file, eof=true
hello from barge
```
<p align="center"><sub>Server and client on one Mac (macOS 27); barge's log is trimmed with …</sub></p>

> [!WARNING]
> **Beta.** A Mac that holds a file open while barge restarts can loop on reclaim until it
> reboots ([#7](https://fg.jo/art/barge/issues/7)), so unmount the Macs before a restart.
> barge has served one NAS on port 2049 since 2026-11-09. `main` moves
> only to a commit that passes the tests on macOS and in a Linux guest, there also as the NAS's
> 32-bit ARM build under emulation. Beta ends when #7 has a restart policy and the open
> protocol defects (#18, #19, #23) are fixed.

## Rationale

barge was written for a WD My Cloud EX2 NAS with one ARMv7 core and 512 MB of RAM, running
Alpine on a self-built 6.12 kernel. The NAS served its shares through kernel nfsd at NFSv3
only, with a 64 KiB `max_block_size`; the request that started the project asked for
"parallel reads, latest version of protocol and large blocks"
([lathe-tutorials#54](https://fg.jo/art/lathe-tutorials/issues/54)). Raising either limit
meant stopping the server that held the data or rebuilding the kernel. NFSv4.1 clients need
no rpcbind or mountd, so a second server can run as an ordinary program on its own port beside
the kernel's. barge is that program, built part by part in the
[nas-nfs-server-zig](https://la.the/nas-nfs-server-zig/) tutorial, and it has replaced nfsd on
the NAS since 2026-11-09.

## Features

- Serves one directory at NFSv4.1 (macOS) and NFSv4.2 (Linux) on one TCP port, and grants
  reads of up to 1 MiB. READ data leaves through `sendfile`; a warm 256 MiB read from the NAS
  to three wired Linux hosts reached 110.8 MB/s, the gigabit wire.
- Grants read delegations backed by kernel read leases and inotify, and recalls them over the
  back channel when the file changes on the NAS, also after a Linux client's connection
  drops. The client holding one keeps it through its own writes, renames and attribute
  changes. Delegations need a Linux server.
- Keeps handles valid across restarts and folder renames: a handle is the kernel's file handle
  plus a SipHash tag keyed by `barge.key`. After a restart, the clients recorded in
  `barge.clients/` reclaim their opens and delegations in a grace period that ends when the
  last of them sends RECLAIM_COMPLETE.
- With WRITABLE, creates, writes, renames, links and removes files, sets attributes, and holds
  byte-range locks; a full disk or quota reaches the client as NOSPC or DQUOT.
- Implements NFSv4.2 server-side COPY through `copy_file_range` (a 128 MiB `cp` takes 3.76 s
  as 32 COPYs, against 4.91 s as 128 WRITEs at 4.1), plus SEEK, ALLOCATE, DEALLOCATE,
  READ_PLUS, and CLONE where the filesystem has reflinks (btrfs; ext4 returns NOTSUPP).
- Stores the extended attributes a Mac writes through a `namedattr` mount as the file's
  `user.*` xattrs, instead of `._` AppleDouble files.

What barge must do, requirement by requirement, is in [openspec/specs](openspec/specs/); why, with the measurements behind it, is in [docs/features.md](docs/features.md).

## Comparison

Compared with Linux kernel nfsd at v6.12 and NFS-Ganesha V15.11, from their source and
configuration reference.

| | barge | [Linux nfsd](https://github.com/torvalds/linux/tree/v6.12/fs/nfsd) 6.12 | [NFS-Ganesha](https://github.com/nfs-ganesha/nfs-ganesha) V15.11 |
|---|---|---|---|
| Runs as | a user-space process (Zig) | part of the kernel | a user-space daemon (C) |
| NFS versions | 4.1, 4.2 | 3, 4.0, 4.1, 4.2 | 3, 4.0, 4.1, 4.2 |
| Exports | one directory; one uid:gid for every client, or barge's own | many in `/etc/exports`, options per export and client | many `EXPORT` blocks, options per export and client |
| Security | AUTH_SYS, credentials not used; IPv4 host list | AUTH_SYS, Kerberos (krb5, krb5i, krb5p), RPC over TLS | AUTH_SYS, Kerberos, RPC over TLS |

nfsd and NFS-Ganesha are the choice for NFSv3 or 4.0 clients, Kerberos, or several exports
with their own options (open for barge as [#27](https://fg.jo/art/barge/issues/27)); Ganesha
also serves 9P and pNFS.

## Requirements

- Zig 0.17.1 exactly, to build; CI checks the version.
- Linux, with barge running as root, for read delegations, kernel file handles, SQUASH,
  ALLOCATE and CLONE (`open_by_handle_at` needs CAP_DAC_READ_SEARCH). A macOS build serves
  without them.
- Clients that speak NFSv4.1 or 4.2; there is no NFSv3 or 4.0.

## Installation

```sh
git clone https://fg.jo/art/barge.git
cd barge
zig build -Doptimize=ReleaseFast
install -m 755 zig-out/bin/barge ~/.local/bin/
```

For the NAS, `zig build -Doptimize=ReleaseSafe -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a --prefix nas`
cross-builds a static ARM binary, and [nas/openrc](nas/openrc/README.md) installs it as an
OpenRC service. A git hook on this Mac installs every commit of `main` that passes `tools/ci/check.sh` but never restarts the service.

## Usage

Start barge from the directory that should hold its state; the second argument is the
export. Linux mounts with `sudo mount -t nfs -o vers=4.2,port=20490 HOST:/ /mnt/barge`; on a
Mac, `mount_nfs -o vers=4.1,port=20490,rsize=1048576,namedattr HOST:/ DIR` runs as your own user. Finder's
"Connect to Server" (`nfs://`) fails with -5014, because there is no mountd.

barge writes into the directory it is started from, not into the export: `barge.key`
(handle MAC key, created on first start; a new key makes every client's handles STALE),
`barge.numbers` (with an exports table, the number each path has in handles, so the table can
be reordered; remove it only together with `barge.key`),
`barge.clients/` (one record per client, drives the grace period after a restart),
`barge.boot` (the number of the last start, so that no restart repeats its write verifier),
`barge.deny` (present while an open denies reads, or until the grace period after it).
Start it from the same directory every time, so that these survive restarts. On Linux,
`kill -USR1` turns the per-operation log on and off without a restart.

## Configuration

```sh
barge PORT DIR WORKERS SLOTS LEASE WRITABLE BUFFERS SQUASH LOG DELEGATIONS CLIENTS
```

Every argument is optional and positional. On the NAS they are the `BARGE_*` variables in
`/etc/conf.d/barge` ([barge.confd](nas/openrc/barge.confd)).

| arg | default | meaning |
|---|---|---|
| PORT | 20490 | TCP port; no rpcbind, mount with `port=` |
| DIR | `.` | the export root |
| WORKERS | 4 | threads per connection |
| SLOTS | 64 | session slots (max 64) |
| LEASE | 90 | lease seconds |
| WRITABLE | 0 | anything but `0` allows every change: OPEN for write or create, WRITE, COMMIT, COPY, CREATE, REMOVE, RENAME, LINK, SETATTR, ALLOCATE/DEALLOCATE, CLONE, named-attribute writes |
| BUFFERS | 0 | request/reply buffers (about 2 MiB each) shared by all connections; 0 = WORKERS + 2. One connection leaves two of them to the others, one address leaves one |
| SQUASH | 0 | `UID:GID`: every client is this user (all_squash); changes run with these filesystem ids, so permissions and ownership are theirs. `0` = barge's own ids |
| LOG | 1 | `0` drops the per-operation lines (COMPOUND and each op), for production |
| DELEGATIONS | 1 | `0` disables read delegation grants for controlled diagnostics |
| CLIENTS | 0 | IPv4 hosts and CIDR networks that may connect, separated by commas (`192.168.88.10,10.1.0.0/16`); other peers are disconnected at accept. `0` = every host, which barge logs at start |

## Scope

For the author's NAS and its Linux and macOS clients, and for readers of the tutorial (its
per-part trees are on branch `part-13`); for other needs see [Comparison](#comparison).
Personal tool, published as-is; the [issues](https://fg.jo/art/barge/issues) are the author's task list.

## Limitations

- Macs and restarts ([#7](https://fg.jo/art/barge/issues/7)): see [docs/macos-recovery.md](docs/macos-recovery.md).
- Throughput is single-core bound per connection: on the NAS's one core, 1 to 8 workers read
  at the same speed.
- Byte-range locks are barge's own: they order NFS clients, not processes on the server.
- The RFC 8276 xattr operations from Linux answer NOTSUPP; only the Mac's named attributes work.
- Without SQUASH, owners must be numeric (`user@domain` gets BADOWNER).

The full list, with issue links, is under [Known limits](docs/features.md#known-limits).

## Development

```sh
zig build test
zig fmt --check src build.zig build.zig.zon
zig build test-build -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a
```

`zig build test` runs the unit tests against a temporary directory; `test-build` builds them for the
NAS or the Linux guest. `BARGE=zig-out/bin/barge python3 tests/run.py tests/wire` tests a barge process over
the wire; [docs/qa/scenarios.md](docs/qa/scenarios.md) lists what is tested where. Probes and benchmarks are in [tools](tools/README.md);
source layout and the [tender](https://fg.jo/art/tender) client are in [docs/GUIDE.md](docs/GUIDE.md).

`main` moves only to a commit that passes the merge gate, [`tools/ci/gate.sh`](tools/ci/gate.sh): formatting, linters, the specs, a build for each target, and every test on this Mac and in a Linux 6.12 guest (QEMU, see [`tools/vm/run.py`](tools/vm/run.py)), there both as 64-bit ARM and as the NAS's own build under emulation. It takes 2 to 4 minutes. The git hooks in `hooks/` run it before a commit, merge, rebase, reset or pull moves the local `main`, and before a push to a remote's `main`; `hooks/gate HEAD` on a branch does it ahead of time, since a tree that has passed is not checked again. They are armed by `git config core.hooksPath hooks`, which a fresh clone sets once.

Once `main` has moved, `hooks/ci-main` runs `tools/ci/check.sh` (the same checks, then the NAS artifact) and `tools/ci/install.sh`, which installs the artifact on the NAS while the commit is still `main`'s head and never restarts the service. It works in a clone of its own, one run at a time. In `~/.local/state/barge-ci`, `hook.log` has a line per run, `gate.log` and `ci.log` the last output, and a failure leaves its tail in `FAILED` and shows a macOS notification. The Forgejo workflow runs the installer's tests with Linux tools, on the `laptop-mbp` runner, and installs nothing.
