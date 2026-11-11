# Experiments and probes

Each script describes its arguments and setup in its header. Run shell scripts
with their shebang's shell; most use zsh. Python probes use Python 3.

| Directory | Purpose |
|---|---|
| `benchmarks/` | Cold reads, concurrent streams, READ counts and sendfile measurements |
| `delegations/` | Open counts, recalls, replacements, hard links, renames and unprivileged exports |
| `leases/` | Lease expiry, courtesy clients and readers paused across a lease |
| `protocol/` | Sessions, reply replay, operation ordering, READDIR verifiers, handles and READLINK |
| `recovery/` | Restarted servers, persistent client records, reclaim, deny modes and grace periods; `triggers/` runs #7's no-restart triggers from a Mac against barge or kernel nfsd |
| `transport/` | Listener restart and address reuse |
| `vnfs/` | Batched small-file reads and NFSv4.2 server-side copy |
| `ci/` | Release provenance, NAS install and the installer's own tests (run by CI) |

Shell scripts resolve local Python helpers relative to their own location. Output
files and relative binary/export arguments still use the caller's working directory.
The protocol probes that share `two_sequence.py` and `readdir_verifier.py` live
together in `protocol/` and can be run directly without setting `PYTHONPATH`.
Some protocol probes still expect what an earlier part printed: `readdir_verifier.py`
expects NOT_SAME (READDIR now ignores the cookie verifier), `readlink.py` and
`hardlink_fh.py` assume path handles (a forged path is now BADHANDLE), and
`leases/lease.py` expects RESOURCE at a ninth client (the table holds 64).

For a server already running locally on port 20490:

```
python3 tools/protocol/two_sequence.py 127.0.0.1 20490
python3 tools/protocol/too_many_ops.py 127.0.0.1 20490
python3 tools/protocol/sessions.py 127.0.0.1 20490
```

The vNFS check starts its own writable server on port 20490 and creates test files
in the supplied export. Run it from a scratch directory so its server state and
log stay there:

```
python3 /path/to/barge/tools/vnfs/vread.py check /path/to/barge/zig-out/bin/barge /path/to/scratch-export
```

Most shell experiments require the tutorial's NAS, SSH host aliases, mounted NFS
clients and per-part binaries (`barge7`, `barge13`, etc.). Check their headers before
running them. `benchmarks/sfprobe_basic.py` is the original CPU-only sendfile probe;
`benchmarks/sfprobe.py` also measures NIC interrupts, softirqs and transmitted packets.

`recovery/macos_held_read.py FILE --seconds 60` checks a held descriptor across
a separately controlled disposable-server restart. See the
[macOS recovery comparison](../docs/macos-recovery.md) for setup and limits.
