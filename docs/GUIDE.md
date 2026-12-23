# barge developer guide

Moved from the README on 2026-11-11. What barge must do is in [openspec/specs](../openspec/specs/),
one spec per capability; why, with measurements and known limits, is in [features.md](features.md); the
NAS service is in [nas/openrc](../nas/openrc/README.md). A behaviour change starts as an OpenSpec
change (`openspec new change <name>`), whose delta specs are archived into `openspec/specs/`.

## Layout

```
src/main.zig         arguments, startup and accept loop
src/allow.zig        the CLIENTS host and network list
src/transport.zig    TCP workers, buffer pool and sendfile
src/xdr.zig          XDR encoding and decoding
src/rpc.zig          ONC RPC framing and authentication
ksy/nfs4_xdr.ksy     the call header and session arguments, in Kaitai Struct
src/gen/             the parser generated from it; src/wire.zig and src/nfs/args.zig use it
vendor/kaitai/       the runtime of the generated parser
src/export.zig       filesystem handles and export access
src/log.zig          worker-prefixed logging
src/nfs/             protocol, state and operations (see below)
src/tests*.zig       server regression tests, run by zig build test
tests/wire/          a scriptable NFS client (nfs4.py) and the tests of a barge process over the wire
tests/kernel/        tests through the Linux NFS client, in the guest only
tests/run.py         runs either in several processes
build.zig            build, run, test
hooks/, tools/ci/    the merge gate, CI and the NAS install
tools/vm/            the Linux 6.12 test guest
tools/               also tutorial experiments and protocol probes, grouped by topic
nas/bin/             cross-built binaries for the NAS (gitignored)
```

`src/nfs/server.zig` owns the shared state and exposes its methods through aliases
to the domain modules. `protocol.zig` re-exports the NFSv4 numbers from [keel](https://github.com/artmsh/keel) and defines channel limits;
`compound.zig` dispatches operations; `clients.zig` handles identities, leases,
sessions and reply caches; `opens.zig` handles open owners and stateids;
`locks.zig` handles byte-range locks, OPEN_DOWNGRADE and TEST/FREE_STATEID;
`delegations.zig` handles kernel leases and recalls; `files.zig` handles metadata,
directory listings, READ, WRITE, COMMIT and COPY; `attributes.zig` encodes
attributes; `recovery.zig` handles persistent records and restart grace;
`extended.zig` implements sparse files, allocation and CLONE; `named.zig` serves named
attributes (OPENATTR) as the file's `user.*` xattrs; `background.zig` runs the sweeper and
Linux notification loop.

The RPC call header, the COMPOUND header and the arguments of SEQUENCE, EXCHANGE_ID, CREATE_SESSION and
BIND_CONN_TO_SESSION are read by the generated parser, every other operation by hand with `xdr.zig`. After a change to
`ksy/nfs4_xdr.ksy`, generate it again with the Zig target of
[kaitai-struct-zig](https://github.com/artmsh/kaitai-struct-zig), then format it:
`kaitai-struct-compiler -- -t zig --outdir src/gen ksy/nfs4_xdr.ksy && zig fmt src/gen`. `-Dxdr=pure` builds barge
with the hand-written reads it replaced, which PROP-15 compares it with, and `zig build bench -Dxdr=kaitai|pure` the
benchmark of the two (on the Mac 23 and 17 ns for the headers of a request, 2026-12-23).

The [tools guide](../tools/README.md) lists experiment groups and invocation examples.

Branch `part-13` holds the clean per-part trees of the tutorial (Parts 6 to 13); `main`
is Part 13 with every exercise merged in, plus the production work the tutorial does not
cover (issues #1-#9: squash, SETATTR, locks, named attributes, NFSv4.2 extras, CI).

## Tests and probes

`tools/ci/gate.sh` runs every automated test, on the Mac and in a Linux 6.12 guest, and is what `main` has to
pass; [qa/scenarios.md](qa/scenarios.md) says what each covers. `zig build test` drives `compound()` against a
temporary directory. On macOS that leaves out delegations, kernel handles, squash, xattrs, allocation, CLONE
and `copy_file_range`: for those, build `zig build test-build -Dtarget=aarch64-linux-musl` and run
`tools/vm/run.py . 'cd /ext4 && /host/zig-out/bin/test'`. The property tests (src/tests_properties.zig) take
`BARGE_PROP_SEED=N`, one more seed, such as the one a failure printed, and `BARGE_PROP_RUNS=N`, the N seeds after
it as well: `zig build test-build && BARGE_PROP_RUNS=1000 zig-out/bin/test`. The probes and benchmarks that
reproduce each measurement in [features.md](features.md) are grouped by topic in the
[tools guide](../tools/README.md); the `tools/protocol/*acceptance.py` probes need a disposable export.
Branch `part-13` holds the tutorial's own tree for each of Parts 6–13, so a regression can be bisected
against the tutorial before the exercises and production work on `main`.

## Clients

[tender](https://github.com/artmsh/tender) (`~/projects/tender`) is the reference implementation of the client
side: the same protocol as barge, written from the client's end in Zig 0.17, with a C ABI and a Babashka
namespace. Read it before changing what barge sends a client (EXCHANGE_ID, CREATE_SESSION, SEQUENCE,
READDIR with attributes, READ with the anonymous stateid), and before writing a new client for barge,
because glance, vitrine and cine build on it. Its `scripts/smoke.sh` starts a barge on a fixture tree and
checks a walk, byte-identical reads and that no OPEN reached the server, so it is the quickest check that a
server change still serves a real client. Both take the NFSv4 numbers from
[keel](https://github.com/artmsh/keel). Each still carries its own copy of XDR and ONC RPC; [shared-core.md](shared-core.md)
lays out moving those into keel too.
