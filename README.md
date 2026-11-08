# barge

A single-file NFSv4.1/4.2 server in Zig 0.17.1, written one part at a time for the
[nas-nfs-server-zig](https://la.the/nas-nfs-server-zig/) tutorial. It serves one directory
over TCP without rpcbind, mountd or any kernel support: sessions with a slot reply cache,
read delegations recalled over the backchannel, a lease, a restart grace period with client
records, and NFSv4.2 Server Side Copy. Linux and macOS clients mount it as is. Read-only
unless asked.

## Build and run

```
zig build -Doptimize=ReleaseFast
zig build test
./zig-out/bin/barge PORT DIR WORKERS SLOTS LEASE WRITABLE BUFFERS
```

Every argument is optional and positional.

| arg | default | meaning |
|---|---|---|
| PORT | 20490 | TCP port; no rpcbind, mount with `port=` |
| DIR | `.` | the export root |
| WORKERS | 4 | threads per connection |
| SLOTS | 64 | session slots (max 64) |
| LEASE | 90 | lease seconds |
| WRITABLE | 0 | anything but `0` enables WRITE, COMMIT, COPY, CREATE |
| BUFFERS | 0 | shared request/reply buffers; 0 = one per worker |

```
sudo mount -t nfs -o vers=4.2,port=20490 HOST:/ /mnt/barge
```

barge writes into the directory it is started from, not into the export: `barge.key`
(handle MAC key, created on first start; a new key makes every client's handles STALE),
`barge.clients/` (one record per client, drives the grace period after a restart),
`barge.deny` (present while a grace period is in force). Start it from the same directory
every time, so the key and the records survive restarts.

Delegations need Linux (inotify, `open_by_handle_at`); on macOS the server runs without
them. Throughput is single-core bound per connection.

## Layout

```
src/main.zig   the whole server, tests at the end
build.zig      build, run, test
*.sh *.py      the tutorial's measurement scripts; each says what it does in its header
tools/         protocol probes (sequence replay, readdir verifier, hard-link handles)
nas/bin/       cross-built binaries for the NAS (gitignored)
```

Branch `part-13` holds the clean per-part trees of the tutorial (Parts 6 to 13); `main`
is Part 13 with every exercise merged in.
