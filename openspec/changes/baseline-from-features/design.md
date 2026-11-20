# Design

## Context

See proposal.md, *Why*. Today `docs/features.md` (283 lines) is the only statement of barge's behaviour. Each user-story bullet mixes four kinds of content:

1. behaviour;
2. reasons;
3. measurements;
4. origins (`P<n>`, `ex<n>-<m>`, `#n`, commits).

OpenSpec specs can carry only the first. A requirement states one behaviour in at most 500 characters and needs at least one WHEN/THEN scenario. `openspec/specs/` is empty, so every capability arrives as an ADDED delta.

## Goals / Non-Goals

**Goals:**
- Every behaviour claimed in features.md exists as exactly one requirement, checked against the source at `c120aa0`.
- features.md keeps what specs cannot hold, and nothing in it restates a SHALL.
- After this change, the repository has one rule for where behaviour is written down.

**Non-Goals:**
- Changing any server behaviour, or fixing a discrepancy found during verification. Any such discrepancy is filed as an issue and the spec states what the code does.
- Performance requirements. Measurements stay narrative and become no SHALL bounds.
- Migrating other projects' features.md files (awl, kiln, cine, TV ports).

## Decisions

### Baseline through one change, not hand-written main specs
`openspec archive` turns the ADDED deltas into `openspec/specs/`.
- **Alternative:** write `openspec/specs/*/spec.md` directly. That skips `validate --strict` on deltas, leaves no archived record of the migration, and goes against OpenSpec's flow.

### 15 capabilities following features.md's headings
The capabilities follow features.md's headings, with these splits:
- file handles, directory listing and attributes are separated out of *Mounting* and *Seeing changes*;
- locking is separated out of *Writing*;
- access control is separated out of *Writing*, because it spans read and write paths;
- *Maintaining barge* becomes `delivery`. It covers only the CI and install contract. Tests and probes are developer tooling and belong in GUIDE.md.

**Alternative:** one capability per NFS operation. Rejected: it scatters cross-cutting behaviour such as courtesy, grace and squash over many specs.

### Known limits split by kind
Testable limits become requirements that state the refusal:
- MINOR_VERS_MISMATCH;
- RFC 8276 NOTSUPP;
- CLONE NOTSUPP on ext4;
- BADOWNER;
- no back-channel fallback;
- the Mac flag suppression.

Open defects stay in features.md's *Known limits*, linked to their issues: #7 Mac restart loop, #22 `dot_clean` EPERM, and READ_PLUS untested by kernels. Consequences of a stated requirement stay there too, as the user-visible cost of that requirement: Finder `nfs://` -5014 follows from "no mountd", and nconnect against nfsd follows from "single back channel".

**Why:** a spec states intended behaviour, and a bug is not intended.

### features.md becomes a narrative indexed by capability
- Each section keeps its user story ("As a user I want to … in order to …"), its reasons, its measurements and its origins.
- Each section links to `openspec/specs/<capability>/spec.md`.
- Sentences that only restate a requirement are removed.
- *Evidence* gains a line naming the spec baseline commit.

The rewrite follows WRITING-STYLE.md and the existing AGENTS.md "short, no duplication" rule.

**Alternative:** delete features.md and move reasons into design.md. Rejected: an archived design.md is no longer read, and the README already presents features.md as "Features in depth".

### Specs name external interfaces, not internals
- Allowed: configuration names (`BARGE_*`), files (`barge.key`, `barge.clients/`), wire codes and syscalls whose observable effect matters (`sendfile`, `O_LARGEFILE`, `copy_file_range`).
- Not allowed: Zig function names (`loseBackchannel`, `grantRecalled`). These stay in features.md where they explain a reason.

### Verification before archive
The specs were drafted from features.md. Each requirement is then checked against `src/` and the tests, and corrected to what the code does. Where the code and features.md disagree, the code wins for the spec, and features.md is corrected in the same rewrite.

Each requirement's test or probe is recorded in a coverage table in `tasks.md`'s verification section, or marked untested. That gives the next change a list of missing tests without adding requirements for them.

### Workflow rule in AGENTS.md
The rule becomes:
- A behaviour change starts as an OpenSpec change. Its delta specs are the record, and archiving updates `openspec/specs/`.
- Update features.md only when a reason, a measurement, an origin or a known limit changes.
- Keep features.md short, and check it for ambiguity, gaps, contradiction and duplication against the specs.

### openspec/config.yaml
- **`context`:** what an agent cannot infer from the code.
  - Target: WD EX2, one ARMv7 core, 512 MB RAM, 32-bit address space, Alpine, kernel 6.12.
  - Toolchain: Zig 0.17.1.
  - CI runs `zig build test` on macOS, so Linux-only paths (delegations, kernel handles, squash, xattrs, allocation, CLONE) are verified only by probes on Linux or the NAS.
  - Clients: macOS 27 at 4.1, Linux 6.17/6.18 at 4.2, the owner's own clients.
  - The service must not be restarted unattended while #7 is open.
- **`rules.specs`:** cite measurements only in features.md; name the observable interface; put Mac and Linux client quirks in scenarios.
- **`rules.tasks`:** each behaviour change includes updating the features.md narrative when a reason or measurement changes.

### tv-port skill
`references/docs.md` and `SKILL.md` step 1: if the project has an OpenSpec root (`openspec list --json` returns a root), record behaviour as OpenSpec specs and keep features.md as narrative; otherwise keep today's features.md format. The change touches the agents-setup repository and follows its own commit flow.

## Risks / Trade-offs

- **[Risk]** A spec freezes a claim that features.md got wrong; one such case was already found (RESTART_RECLAIM_NEEDED goes to Macs too). → **Mitigation:** the code verification pass before archive, one capability at a time, with `file:line` evidence.
- **[Risk]** features.md and the specs drift again. → **Mitigation:** the AGENTS.md rule puts behaviour only in specs, and features.md links instead of restating.
- **[Trade-off]** 116 requirements is many to review at once. → They are split across 15 capabilities, so review goes capability by capability.
- **[Risk]** The `#known-limits` anchor and other deep links break. → **Mitigation:** keep the *Known limits* heading in features.md, so the anchor survives, and fix the README and GUIDE links in the same commit.

## Migration Plan

1. Verify the specs against the code, correct them, and run `openspec validate --strict`.
2. Rewrite features.md, AGENTS.md, config.yaml, README and GUIDE in one commit.
3. Archive the change, which creates `openspec/specs/`, and commit.
4. Update the tv-port skill in agents-setup separately.

Rollback is `git revert`. No runtime component is involved.
