# Tasks

## 1. Specs checked against the code

- [x] 1.1 Draft 15 delta specs (116 requirements) from docs/features.md; `openspec validate baseline-from-features --strict` passes
- [x] 1.2 Check every requirement and scenario against `src/`, `nas/openrc/` and `.forgejo/` at `c120aa0`, correct each to what the code does, and re-run `openspec validate --strict` (passes)
- [ ] 1.3 Owner review: read the specs one capability at a time and confirm each corrected requirement states intended behaviour, not an accidental one. Verify by recording any requirement the owner calls a bug as an Forgejo issue, with the spec still stating current behaviour

## 2. features.md becomes the narrative

- [x] 2.1 Rewrite docs/features.md:
  - each section keeps its user story, reasons, measurements and origins, and links to `../openspec/specs/<capability>/spec.md`;
  - remove every sentence that only restates a requirement;
  - keep the *Known limits* heading so the `#known-limits` anchor survives;
  - add the spec baseline commit to *Evidence*.

  Verify: every capability is linked at least once (`rg -o 'openspec/specs/[a-z0-9-]+' docs/features.md | sort -u` lists all 15), and the file is shorter than 283 lines.
- [x] 2.2 Correct the features.md claims that verification found wrong. Verify each against the cited code:
  - "never lowers `maxread`": it is a fixed 1 MiB, the response limit minus 4 KiB;
  - COPY: barge caps each COPY at 4 MiB, and the client re-issues COPY for the remainder;
  - cutover.sh unmounts and remounts the Mac itself, and rollback lives in its comments;
  - the install retry runs 5–80 s backoff, about 155 s, not "two minutes";
  - the grace period is max(lease, lease in `barge.deny`);
  - `RESTART_RECLAIM_NEEDED` goes to Macs too, and only to clients that reconnect during grace;
  - "a compound that fails after SEQUENCE gives its slot back" applies only to compounds that abort without a reply;
  - the named-attribute size limit is 64 KiB → FBIG, and NOSPC comes from the filesystem;
  - READDIR `rdattr_error` is returned only when requested;
  - `d_off` cookies are Linux-only;
  - handles survive restarts only while the export order in the exports table is unchanged;
  - the owner override covers data operations only, and WRITE does no mode check;
  - the squash defaults: binary none, OpenRC 501:1000.
- [x] 2.3 Move developer tooling (unit tests, `test-build`, probes, the `part-13` branch) from features.md's *Maintaining barge* to docs/GUIDE.md, since no spec covers it. Verify that GUIDE.md names `zig build test`, `zig build test-build` and `tools/README.md`.

## 3. Workflow rule and links

- [x] 3.1 Rewrite AGENTS.md:
  - behaviour changes start as an OpenSpec change whose delta specs are the record;
  - update features.md only when a reason, measurement, origin or known limit changes;
  - keep features.md short and free of ambiguity, gaps, contradictions and duplication with the specs.

  Verify: AGENTS.md no longer says "ALWAYS update docs/features.md when adding new features".
- [x] 3.2 Fix the README links (`README.md:6`, `:68`, `:159`): "Features in depth" stays on features.md, add a "Specs" link to `openspec/specs/`, and point the line 159 known-limits link at the surviving anchor. Verify that each link target and anchor exists. A link check with `lychee --offline README.md docs/*.md`, or rg on the targets, is enough.
- [x] 3.3 Fix the `docs/GUIDE.md:4` and `:40` links: behaviour lives in `openspec/specs/`, and reasons and measurements stay in features.md. Verify the same way as 3.2.

## 4. OpenSpec configuration

- [x] 4.1 Fill `context` in `openspec/config.yaml` with:
  - the NAS: WD EX2, one ARMv7 core, 512 MB, 32-bit, Alpine, kernel 6.12;
  - Zig 0.17.1;
  - CI runs unit tests on macOS, so the Linux-only paths are checked only by probes;
  - the client set: macOS 27 at 4.1, Linux 6.17/6.18 at 4.2, the owner's clients;
  - never restart the service unattended while #7 is open.

  Verify: `openspec instructions specs --change baseline-from-features --json` shows the context.
- [x] 4.2 Add `rules.specs`:
  - measurements go only in features.md;
  - name observable interfaces, not Zig internals;
  - state platform scope (Linux build or macOS build) where behaviour differs;
  - client quirks go in scenarios.

  Add `rules.tasks`: update the features.md narrative when a reason or measurement changes. Verify the rules appear in `openspec instructions` output for the specs and tasks artifacts.

## 5. Test coverage gaps

- [x] 5.1 File one Forgejo issue listing the requirements verification found untested. Verify the issue exists and links this change. The requirements:
  - **read-path:** grant sizes and maxread, zero-copy READ, 4 GiB round trip, shrink mid-send, default workers, TCP_NODELAY, REP_TOO_BIG cut.
  - **client-state:** aborted compound slot rollback, CLIENTID_BUSY, 1,024-open capacity, LOCKT conflict release, removed-while-open WRITE/OPEN_DOWNGRADE/LOCKU/DELEGRETURN.
  - **locking:** LOCK GRACE, lock stateid with COPY, locks not applied to the filesystem.
  - **delegations:** grant and write-open refusal (unit), sweep interval and ctime sweep, inode-only watching, AUTH_SYS on callbacks, 20 ms after BIND_CONN, single back channel, DELEG_REVOKED on the CLONE source.
  - **restart-recovery:** key mode 0600 (unit).
  - **mount-and-exports:** NFSv4.0 refusal, single-tree subdirectory mount, SECINFO_NO_NAME on the pseudo-root.
  - **access-control:** chmod/utimes retry with barge's ids.
  - **file-handles:** tag made with another key.
  - **directory-listing:** cookies across removal, `rdattr_error` entries, long paths.
  - **file-attributes:** answered-subset bitmap, free space, `space_used`, change = ctime, `hidden=false`.
  - **write-path:** umask 0.
  - **named-attributes:** xattr NOSPC and FBIG, RFC 8276 ops other than GETXATTR.
  - **nfsv42-extras:** the 4 MiB COPY cap.
  - **nas-service:** SIGUSR1 toggle, RLIMIT_NOFILE, cutover.
  - **delivery:** an explicit no-restart assertion.

## 6. tv-port skill (agents-setup repository)

- [x] 6.1 In `~/projects/agents-setup/skills/tv-port/references/docs.md` and `SKILL.md` (description and step 1 of the docs phase): when `openspec list --json` reports a root, record behaviour as OpenSpec specs and keep `docs/features.md` as narrative; otherwise keep the current features.md format. Verify with `rg -n 'openspec' skills/tv-port`, and commit in agents-setup following its own flow.

## 7. Integration

- [x] 7.1 Run `openspec validate baseline-from-features --strict`, `zig build test` (unchanged code, as a sanity check) and the link checks from 3.2–3.3 together. All pass.
  Result (2026-11-20): validate and link checks pass (links into `openspec/specs/` resolve to this change's specs until archive). `zig build test` failed once with no source change, and the same test binary with that seed (0xeda33e77) then passed in five reruns, as did two further `zig build test` runs. The flake predates this change and is not attributed to a test yet.

## Workflow follow-up

- Archive with `openspec archive baseline-from-features`. Then check that `openspec list --specs` shows 15 capabilities and that no main spec has a `TBD` Purpose.
- Commit the docs, config and archived specs in one commit on a branch, as AGENTS.md and the user require.
