# macOS restart recovery comparison — 2026-11-09

[Issue #7](https://fg.jo/art/barge/issues/7) remains open. A matching failure on
Linux kernel nfsd narrows this to a macOS client recovery path; no general
server-side fix or safe unattended restart has been established.

The client was macOS 27.0.1, Darwin 27.0.0. Servers used isolated exports,
state directories and ports. Current barge included the implementation merged
in PR #10. The reference was Linux 6.17.13-2-pve kernel nfsd. Both used a
10-second lease; reference nfsd also used a 10-second grace period. The NAS
production service was not restarted.

| Server / workload | Observation |
|---|---|
| Current barge, Linux x86_64, delegations off, no attribute cache, held descriptor | Unchanged-file read recovered after an approximately seven-second pause |
| Current barge, NAS ARMv7, delegations off, no attribute cache, held descriptor | One read took 7.319 seconds; all 60 reads returned identical bytes, through 70.9 seconds |
| Current barge, NAS ARMv7, delegations off, normal attribute cache | No post-restart read completed before forced unmount; 28 NO_GRACE / COMPLETE_ALREADY / BAD_STATEID cycles |
| Kernel nfsd, normal attribute cache, held descriptor | Same loop: captured 22 NO_GRACE, 22 COMPLETE_ALREADY and 23 BAD_STATEID replies, no normal OPEN; capture spans 28.3 seconds |
| Kernel nfsd, no attribute cache, held descriptor plus fresh opens | Recovered after a 12.102-second read; both held and fresh reads returned changed file contents |

Normal-cache mounts used `vers=4.1,port=PORT,timeo=10,retrans=2`. The no-cache
variant added `acregmin=0,acregmax=0`. Every reader used Darwin F_NOCACHE to
force data reads. The successful cases do **not** validate no-cache mounts as a
general workaround: restart timing, delegations, lease lapse and callback loss
remain to be covered. Earlier NAS tests also reproduced with delegations on.

In the kernel reference capture, READ used stateid
`000000012fe2f16a18608ca202000000` both before restart and after recovery.
The client established a new session, sent RECLAIM_COMPLETE, received NO_GRACE
for CLAIM_PREVIOUS, then retried the old READ. Each failed READ caused another
recovery cycle. Kernel SEQUENCE replies carried no restart flags, so barge's
RESTART_RECLAIM_NEEDED flag is not necessary for this failure.

Apple's published [nfs4_subs.c](https://github.com/apple-oss-distributions/NFS/blob/main/kext/nfs4_subs.c)
helps explain the trace: `nfs_recover` marks deny-none opens for later reopen
after NO_GRACE, while `nfs41_request_error_should_restart` requests a retry after
recovery. In [nfs_socket.c](https://github.com/apple-oss-distributions/NFS/blob/main/kext/nfs_socket.c),
`nfs_request_async_finish` resends the existing request; it does not rebuild the
READ stateid through `nfs_get_stateid`. This is a source-level explanation
consistent with the wire evidence, not an instrumented proof of the installed
kernel's internals. A GETATTR before READ can move recovery ahead of READ
construction, consistent with the no-cache results.

For reproduction, mount a disposable export containing an unchanged `file`, run:

```sh
python3 tools/recovery/macos_held_read.py /path/to/disposable-mount/file --seconds 60
```

After several completed reads, kill and restart **only the isolated server**
using the same state directory. Capture TCP traffic and server logs. A hard
read can outlive the requested observation interval; force-unmount only the
disposable mount to terminate it. Repeat with and without attribute caching.
The probe checks the first 64 bytes and never opens a fresh descriptor during
the test. For the reference, hold a local writable descriptor on the exported
file to prevent a read delegation from masking wire reads.

A human should file Apple Feedback: **NFSv4.1 async READ retries an obsolete
stateid after restart recovery and loops against both barge and Linux nfsd**.
Attach the reproducer, mount options, client build and packet capture. No
external tracker ticket was filed. Keep rejecting invalid/late reclaims and
keep automatic service restarts disabled. Remaining closure work is a client
fix or a standards-compliant workaround verified across repeated restarts,
lease lapse and callback loss.
