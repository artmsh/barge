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

## Without a restart — 2026-11-10

The ~3-hour loop in #7 had no server restart. Four triggers were tried against
an isolated barge on laptop-mbp (x86_64, Linux 6.17): 10 s lease, read
delegations on, SQUASH 501:1000. The client was macOS 27 (Darwin 27.0.0)
mounting `vers=4.1,port=PORT,timeo=10,retrans=2` (hard, attribute cache on) and
running `macos_held_read.py`. An nft rule that drops the Mac's traffic to the
port in both directions stood in for sleep. That is not the same as sleep: the
Mac's TCP keeps retransmitting, and a sleeping Mac does not. Each run kept its
server log (per-operation lines) and a pcap. Counts run to 60 s after the
block ended, or, for (b) and (d), to 60 s after the conflicting append returned,
which made those windows about 86 s and 73 s after traffic resumed.
[`tools/recovery/triggers/`](../tools/recovery/triggers/) holds the harness:
`server.sh` on the Linux host, driven from the Mac by
`mac_trigger.sh barge|nfsd <label> <kind> <block-s> <observe-s>`. It observes
from the end of the block, not from the append's return.

| Trigger | main (`bf36e8c`) | With courtesy kept for clients that hold state |
|---|---|---|
| (a1) Mac silent 30 s, 3 leases | Courtesy, renewed by its next SEQUENCE. One read took 29 s; no recovery | — |
| (a2) Mac silent 130 s, 13 leases | Released at 101 s with its open. On return: BADSESSION, a full recovery, then 60 NO_GRACE, 60 COMPLETE_ALREADY and 61 BAD_STATEID, and no read completed: the #7 loop | Renewed by SEQUENCE after 133 s with its open. The blocked read completed (132 s), 62 reads in all, no recovery |
| (c) TCP reset of the Mac's connection (`ss -K`) | Reconnected; one read took 1.0 s; no recovery | — |
| (d) Mac silent 40 s; 13 s in, a local append breaks its read delegation | The recall went unanswered and the delegation was revoked a lease later, unannounced. On return the Mac's SEQUENCE carried seq 7 after 5 (SEQ_MISORDERED: it had skipped an id the server never saw), and the Mac recovered. Its READs used the revoked delegation stateid and got BAD_STATEID: 64 NO_GRACE, 64 COMPLETE_ALREADY, 64 BAD_STATEID | Not rerun; the change does not touch this path |
| (b) Mac silent 60 s; 15 s in, after it went courtesy, a Linux 4.2 client appends | — | Delegation revoked a lease after the recall. On return SEQUENCE renewed the client, READ with the revoked delegation stateid got BAD_STATEID, and recovery looped: 85 NO_GRACE, 85 COMPLETE_ALREADY, 87 BAD_STATEID |

Each run ended with a forced unmount, after which the Mac sent nothing more.

**(a2) was barge's doing.** Linux nfsd keeps a lapsed client that still holds
state as a courtesy client until memory runs short, its client count reaches
its limit, or a conflict comes (`nfs4_get_client_reaplist`). barge released it after ten leases, 15 minutes
at the NAS's 90 s lease, so a Mac asleep longer with a file open woke up to
the loop. barge now keeps such a client with no time limit. Another client's LOCK, LOCKT
or OPEN that the courtesy client's lock or share reservation refuses releases
it first, as nfsd does (`lm_lock_expirable`, `nfs4_resolve_deny_conflicts_locked`).
So does an OPEN or LOCK that finds a table full, taking the courtesy client idle
longest, as nfsd's shrinker does under memory pressure.

**(b) and (d) loop against nfsd too.** Both were run on 2026-11-11 against
Linux 6.17.13-2-pve kernel nfsd on laptop-mbp. It was set up like barge: 10 s
lease and grace, an export squashed to 501:1000, the same Mac, mount options,
probe and nft drop. Counts come from nfsd's tracepoints (`nfsd_compound_status`,
`nfsd_cb_recall`, `nfsd_mark_client_expired`, `nfsd_clid_purged`) and run to
60 s after the conflicting append returned, about 70 s (d) and 75 s (b) after
traffic resumed:

| Trigger | kernel nfsd |
|---|---|
| (d) silent 40 s; 3 s in, a local append breaks its read delegation | The append waited on the recall. When the Mac's lease ran out with the recall pending, nfsd expired the whole client (`nfs4_anylock_blockers` counts `cl_delegs_in_recall`) and the append went through. On return: 3 BADSESSION, then 59 NO_GRACE / 59 COMPLETE_ALREADY / 59 BAD_STATEID; no read completed |
| (b) silent 60 s; 15 s in, after it went courtesy, a Linux 4.2 client opens for write | The OPEN got DELAY. `nfsd_break_deleg_cb` → `try_to_expire_client` expired and purged the courtesy Mac in the same instant. On return: 3 BADSESSION, then 73 NO_GRACE / 73 COMPLETE_ALREADY / 73 BAD_STATEID; no read completed |

The routes differ. barge keeps the courtesy client and revokes only the
delegation, and the Mac's READ with the revoked delegation stateid gets
BAD_STATEID. nfsd expires the client, and the Mac's recovery starts at
BADSESSION. Both end in the Mac's reclaim loop, so neither trigger is a barge
divergence by #7's rule. nfsd never answered DELEG_REVOKED here: a client that
is gone longer than a lease is expired before its delegation would be revoked.
Whether DELEG_REVOKED without the SEQUENCE flag would stop a Mac looping (#18)
is a possible improvement on nfsd and has not been tried.

SEQ_MISORDERED for a skipped slot sequence id is what nfsd's `check_slot_seqid`
answers too.

**In one 5 s `deleg` run each, a recall during a blackout shorter than the
lease looped the Mac against nfsd but not against barge.** These were smoke
runs of the committed harness on 2026-11-11, one per server: nfsd's CB_RECALL
went unanswered, and nfsd set SEQ4_STATUS_BACKCHANNEL_FAULT on the Mac's next
SEQUENCE. The Mac returned the delegation, started over with a fresh
EXCHANGE_ID and looped: 6 NO_GRACE, 5 COMPLETE_ALREADY and 6 BAD_STATEID in the
5 s observed, and no read completed after it. barge does not announce a lost
backchannel to an apple.com client (`bbc9d0c`) and got the recall reply once
the block ended. The Mac's DELEGRETURN reused the slot sequence id of a request
sent during the block and got SEQ_FALSE_RETRY; the Mac tried one reclaim (one
NO_GRACE, one COMPLETE_ALREADY), reopened the file with CLAIM_FH, and its reads
went on, 17 in all. barge revoked the unreturned delegation 12.8 s after the
recall.
