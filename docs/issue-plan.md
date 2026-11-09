# Audited issue implementation

Scope: #9 capacity, #7 macOS recovery, #5 callback version, #6 persistence,
#8 CI/install, #4 NFSv4.2 operations. Baseline: main 24af8b6.

Success: tests and ARM cross-build for every change; isolated Linux protocol and
mounted-client validation for state/filesystem changes; actual workflow/install
runs for CI. Close only verified issues with commit and result links.

Use a bounded 64-client table and heap-allocated Server rather than introducing
unbounded client allocation. Keep callback version with each session. Retain
synchronous durability before state grants. Implement optional 4.2 operations
through checked native filesystem calls with explicit unsupported fallbacks.
These keep the current architecture; dynamic tables, asynchronous persistence,
and emulated non-atomic reflinks add unnecessary protocol/lifecycle uncertainty.

Recovery root cause is unknown. Establish a baseline before persistence changes,
then fix the first demonstrated server defect. Never admit invalid reclaims to
silence the symptom. NAS tests use a separate port, binary, export and state;
production restarts require validated recovery. CI initially installs without
restarting the running service, matching the install request.

Authorized: implementation, isolated builds/tests, commits/pushes, issue updates
and closure after verification. Preserve production data, persistent handle key,
recovery files, existing service config and unrelated workspace files. No other
tracker tickets. Credentials are referenced, never printed or committed.

Verification results (2026-11-09):

- #9: NAS ARM build served 64 simultaneous distinct owners/sessions. The 65th
  got RESOURCE; known-owner reuse and every existing session still worked.
  Server allocation is on the heap; 1 MiB I/O worker stacks avoid exhausting
  the ARM32 address space. Peak observed sample: about 154 MiB RSS/448 MiB VSZ.
- #5: real Linux lease-break callbacks decoded as minorversion 1 and 2 for
  their respective sessions; regression covers the actual callback encoder.
- #6: isolated NAS crash/restart test verifies stateless completion/anonymous
  READ without records, first OPEN recording, repeated OPEN without rewrite,
  valid reclaim, unknown-owner rejection, completion closing reclaim, and
  incomplete-reclaim expiry across a further crash. Incomplete clients lose
  their reconstructed state/session when their records are purged. Injected
  record write, file-sync and directory-sync errors refuse OPEN without state.
  Four baseline completion samples: 300.82, 38.38, 30.71, 801.49 ms; changed:
  5.35, 4.53, 4.57, 4.30 ms. Baseline wrote four records; changed wrote zero.
  Wi-Fi and disk timing were noisy; these are observations, not latency bounds.
- #4: NAS ext4 wire tests and mounted Linux NFSv4.2 allocation, hole punching,
  SEEK_DATA/HOLE and sparse copies passed. A separate Linux btrfs loopback export
  verified successful CLONE, identical data and independence after target writes;
  ext4 correctly refused reflink. READ_PLUS encodes DATA and HOLE segments.
- #7 remains open: baseline macOS 27.0.1/Linux restart livelock reproduced with
  delegations on and off. SEQUENCE RESTART_RECLAIM_NEEDED correction alone does
  not cure it. Apple NFS source's nfs41_exchangeid sends RECLAIM_COMPLETE during
  non-recovery session setup, while SEQUENCE flags trigger SEQSTATUSERR before
  normal reclaim. The observed client completes reclaim before CLAIM_PREVIOUS,
  then repeats stale-state recovery. Root cause is not conclusively isolated.
  Further comparison reproduces the same normal-cache loop against Linux kernel
  nfsd. Current NAS barge recovers with attribute caching disabled in the tested
  held-read case; this is not a general workaround. See [comparison and remaining
  closure work](macos-recovery.md), including the revised human Feedback title.
- #8: isolated Linux tests cover corrupted artifact, wrong provenance, stale
  deployment, interrupted symlink staging, repeated promotion, rollback and
  preservation of existing config/state. CI run/install links are recorded in
  the Forgejo issue after actual successful runs. No automatic restart.

Reusable probes are in tools/protocol/{acceptance,recovery_acceptance,
mounted_acceptance,latency}.py. They require disposable exports; historical
recovery shell scripts contain shared paths and must not be run unchanged.
