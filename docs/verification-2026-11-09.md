# Issue implementation verification — 2026-11-09

Implementation merged in [PR #10](https://fg.jo/art/barge/pulls/10), main
`c3bdaf46430773803c24b0109ffb7a1bcacab306`.

| Check | Observed result |
|---|---|
| Native regressions | 28 passed on macOS, Linux x86_64 and NAS ARMv7 |
| Capacity | 64 distinct live NAS sessions; 65th RESOURCE; reuse preserves all sessions |
| Expanded restart | 64 durable OPEN owners reclaimed after a crash; grace cleanup scanned 74 records, removed ten stale records and retained all 64 completed records/sessions |
| macOS churn | Three v4.1 mount/read/unmount cycles passed on the disposable NAS port |
| Callback wire | Real Linux lease-break callbacks decoded/acknowledged at minorversions 1 and 2 |
| Persistence | Stateless completion and anonymous READ create no record; first OPEN records once |
| Failure injection | Write, file sync and directory sync each refuse OPEN and publish no state |
| Crash/reclaim | Valid reclaim and unknown-owner rejection; duplicate completion; incomplete reclaim loses record, state and session at grace expiry; another crash cannot restore eligibility |
| NFSv4.2 | Mounted Linux allocation, hole punch, sparse copy and SEEK_DATA/HOLE passed |
| READ_PLUS | DATA, short data before a hole, HOLE, EOF and bad-state/range wire checks passed |
| CLONE | btrfs succeeds and target writes leave source unchanged; NAS ext4 returns NOTSUPP; clone_blksize = 4096 on both |
| Installer | Invalid provenance/checksum, interrupted immutable/symlink staging, stale sequence, two promotions, rollback and config/state preservation passed on Linux |

The PR [run 1](https://fg.jo/art/barge/actions/runs/1) and first main
[run 2](https://fg.jo/art/barge/actions/runs/2) succeeded and archived source-bound
ARM artifacts. Run 2 installed main SHA `c3bdaf46430773803c24b0109ffb7a1bcacab306`,
sequence 2, binary SHA256
`333fd6e6ed217b23c1a0cca5209718a0690eab059037c9ad1dfe2872da58ed8f`.
Read-back metadata and installed bytes matched. The production PID remained
9298, running its original inode; OpenRC remained started. Existing service
config and handle-key checksums were unchanged. Repeatability evidence from
the subsequent main push is recorded in [#8](https://fg.jo/art/barge/issues/8).

The second main [run 3](https://fg.jo/art/barge/actions/runs/3) also installed
successfully (sequence 3). A temporary, never-merged failure probe in
[PR #11](https://fg.jo/art/barge/pulls/11), [run 4](https://fg.jo/art/barge/actions/runs/4),
failed its test job, prevented dependent build steps from executing and produced
no artifact or install. The probe PR was closed and its branch removed.

Runner-log review found the first workflow's Linux promotion test had skipped
because flock was absent. [PR #12](https://fg.jo/art/barge/pulls/12) supplies
Python, util-linux, coreutils and diffutils using the NixOS system Nix executable,
and checks required tools before testing. Its [run 7](https://fg.jo/art/barge/actions/runs/7)
and corrected main [run 8](https://fg.jo/art/barge/actions/runs/8) passed both
installer tests with **no skips**, followed by native regressions, artifact and
installation. Earlier runner-environment failures also prevented builds/installs.
Subsequent repeatability and installed provenance are recorded in #8.

All mount, crash and protocol tests used isolated ports, binaries, export data
and state directories. No production service restart was performed.
All temporary NFS mounts and test server processes were stopped after validation.

[Issue #7](https://fg.jo/art/barge/issues/7) remains unresolved. The same macOS
restart livelock occurs with delegations enabled and disabled; the correct
SEQUENCE restart flag does not cure it. The next investigation must trace the
client's transition from session establishment to R_RECOVER and compare the
same client against Linux kernel nfsd. Do not accept invalid CLAIM_PREVIOUS
requests or enable unattended service restarts as a workaround. A conditional
Apple Feedback title and the observed source path are in [the issue plan](issue-plan.md).
