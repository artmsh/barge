# barge

A small NFSv4.1/4.2 server in Zig 0.17.1, written one part at a time for the
[nas-nfs-server-zig](https://la.the/nas-nfs-server-zig/) tutorial. It serves one directory
over TCP without rpcbind, mountd or any kernel support: sessions with a slot reply cache,
read delegations recalled over the backchannel, a lease, a restart grace period with client
records, and NFSv4.2 Server Side Copy. Linux and macOS clients mount it as is. Read-only
unless asked.

## Build and run

```
zig build -Doptimize=ReleaseFast
zig build test
./zig-out/bin/barge PORT DIR WORKERS SLOTS LEASE WRITABLE BUFFERS SQUASH LOG DELEGATIONS CLIENTS
```

Every argument is optional and positional.

| arg | default | meaning |
|---|---|---|
| PORT | 20490 | TCP port; no rpcbind, mount with `port=` |
| DIR | `.` | the export root |
| WORKERS | 4 | threads per connection |
| SLOTS | 64 | session slots (max 64) |
| LEASE | 90 | lease seconds |
| WRITABLE | 0 | anything but `0` allows every change: OPEN for write or create, WRITE, COMMIT, COPY, CREATE, REMOVE, RENAME, LINK, SETATTR, ALLOCATE/DEALLOCATE, CLONE, named-attribute writes |
| BUFFERS | 0 | request/reply buffers (about 2 MiB each) shared by all connections; 0 = WORKERS buffers in all |
| SQUASH | 0 | `UID:GID`: every client is this user (all_squash); changes run with these filesystem ids, so permissions and ownership are theirs. `0` = barge's own ids |
| LOG | 1 | `0` drops the per-operation lines (COMPOUND and each op), for production |
| DELEGATIONS | 1 | `0` disables read delegation grants for controlled diagnostics |
| CLIENTS | 0 | IPv4 hosts and CIDR networks that may connect, separated by commas (`192.168.88.10,10.1.0.0/16`); other peers are disconnected at accept. `0` = every host, which barge logs at start |

```
sudo mount -t nfs -o vers=4.2,port=20490 HOST:/ /mnt/barge
```

barge writes into the directory it is started from, not into the export: `barge.key`
(handle MAC key, created on first start; a new key makes every client's handles STALE),
`barge.clients/` (one record per client, drives the grace period after a restart),
`barge.deny` (present while a grace period is in force). Start it from the same directory
every time, so the key and the records survive restarts.

SETATTR supports truncation, modes, ownership and timestamps. NFSv4.2 SEEK,
ALLOCATE/DEALLOCATE, READ_PLUS (data and holes) and filesystem-dependent CLONE
are implemented. Linux fallocate supplies allocation and hole punching; CLONE
uses native reflinks (btrfs works; ext4 returns NOTSUPP). macOS server builds
return NOTSUPP for allocation and CLONE. Byte-range locks are barge's own: they order NFS clients, not processes on the server. The NAS service is in `nas/openrc/`.

Up to 64 live owners retain independent sessions; a 65th live owner receives
RESOURCE. Recovery records are synced once before each owner first receives
state; stateless sessions and anonymous reads create none.

macOS restart recovery can still livelock ([#7](https://fg.jo/art/barge/issues/7)),
including with delegation grants disabled. Automated installs do not restart
the running service.

Delegations need Linux (inotify, `open_by_handle_at`); on macOS the server runs without
them. Throughput is single-core bound per connection.

## Layout

```
src/main.zig         arguments, startup and accept loop
src/transport.zig    TCP workers, buffer pool and sendfile
src/xdr.zig          XDR encoding and decoding
src/rpc.zig          ONC RPC framing and authentication
src/export.zig       filesystem handles and export access
src/log.zig          worker-prefixed logging
src/nfs/             protocol, state and operations (see below)
src/tests.zig        server regression tests, run by zig build test
build.zig            build, run, test
tools/               tutorial experiments and protocol probes, grouped by topic
nas/bin/             cross-built binaries for the NAS (gitignored)
```

`src/nfs/server.zig` owns the shared state and exposes its methods through aliases
to the domain modules. `protocol.zig` re-exports the NFSv4 numbers from [keel](https://fg.jo/art/keel) and defines channel limits;
`compound.zig` dispatches operations; `clients.zig` handles identities, leases,
sessions and reply caches; `opens.zig` handles open owners and stateids;
`locks.zig` handles byte-range locks, OPEN_DOWNGRADE and TEST/FREE_STATEID;
`delegations.zig` handles kernel leases and recalls; `files.zig` handles metadata,
directory listings, READ, WRITE, COMMIT and COPY; `attributes.zig` encodes
attributes; `recovery.zig` handles persistent records and restart grace;
`extended.zig` implements sparse files, allocation and CLONE; `named.zig` serves named
attributes (OPENATTR) as the file's `user.*` xattrs; `background.zig` runs the sweeper and
Linux notification loop.

The [tools guide](tools/README.md) lists experiment groups and invocation examples.

Branch `part-13` holds the clean per-part trees of the tutorial (Parts 6 to 13); `main`
is Part 13 with every exercise merged in, plus the production work the tutorial does not
cover (issues #1-#9: squash, SETATTR, locks, named attributes, NFSv4.2 extras, CI).
[docs/features.md](docs/features.md) says what barge does and why, with known limits.

## Clients

[tender](https://fg.jo/art/tender) (`~/projects/tender`) is the reference implementation of the client
side: the same protocol as barge, written from the client's end in Zig 0.17, with a C ABI and a Babashka
namespace. Read it before changing what barge sends a client (EXCHANGE_ID, CREATE_SESSION, SEQUENCE,
READDIR with attributes, READ with the anonymous stateid), and before writing a new client for barge,
because glance, vitrine and cine build on it. Its `scripts/smoke.sh` starts a barge on a fixture tree and
checks a walk, byte-identical reads and that no OPEN reached the server, so it is the quickest check that a
server change still serves a real client. Both take the NFSv4 numbers from
[keel](https://fg.jo/art/keel). Each still carries its own copy of XDR and ONC RPC; [docs/shared-core.md](docs/shared-core.md)
lays out moving those into keel too.
