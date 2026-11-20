# Proposal

## Why

`docs/features.md` is barge's only statement of what it must do. In each bullet, behaviour sits alongside the reasons for it, the measurements behind it and its history. As a result no line can be tested as a contract, a change cannot say which promise it alters, and AGENTS.md makes every feature edit rewrite prose by hand. OpenSpec is now set up in the repository but holds no specs, so the migration happens before the next feature lands.

## What Changes

- Turn every behaviour that features.md claims into OpenSpec requirements with WHEN/THEN scenarios, as ADDED deltas across 15 capabilities. Archiving this change creates `openspec/specs/`.
- Turn the testable items under *Known limits* into explicit requirements:
  - NFSv4.0 → MINOR_VERS_MISMATCH;
  - RFC 8276 xattr operations → NOTSUPP;
  - CLONE without reflink → NOTSUPP;
  - BADOWNER for `user@domain` under `no_all_squash`;
  - Mac back-channel exceptions.

  Open defects (#7, #22) stay limits and issues, not requirements.
- Shrink `docs/features.md` to a narrative of reasons, measurements and origins. Each section links to the capability spec that states the behaviour. Behaviour lives only in the specs.
- **BREAKING (process):** rewrite the AGENTS.md rule "ALWAYS update docs/features.md". A behaviour change goes through an OpenSpec change. features.md is updated only when a reason or a measurement changes.
- Repoint the README and GUIDE links that go to features.md. That includes the `#known-limits` anchor, which moves.
- Fill `openspec/config.yaml` `context` with the constraints an agent cannot infer from the code (the NAS hardware, the toolchain, what CI can exercise), and add rules for the specs artifact.
- Outside this repository: make the `tv-port` skill in `~/projects/agents-setup` use OpenSpec specs when a project has an OpenSpec root, and keep `docs/features.md` otherwise.

No server behaviour changes. The specs describe barge as of `c120aa0`.

## Capabilities

### New Capabilities
- `mount-and-exports`: protocol versions, the port, client identity limits, single-tree and exports-table modes, the pseudo-root, per-export fsid and host visibility.
- `file-attributes`: which attributes GETATTR answers and how they map to the filesystem; which attributes SETATTR accepts and how it applies them.
- `directory-listing`: READDIR cookies that stay valid while the directory changes, and entries reported with an error rather than dropped.
- `file-handles`: handle contents, signing, validation, and stability across rename, hard links and restarts.
- `read-path`: transfer sizes, the zero-copy send, large files, short files, batched compounds and per-connection latency settings.
- `delegations`: granting read delegations, detecting NAS-side changes, recalls over the back channel, revocation and per-client exceptions.
- `client-state`: the reply cache, the client and session tables, leases and courtesy, open upgrades, DESTROY_CLIENTID, and files removed while open.
- `locking`: byte-range locks, lock stateids, and how they interact with courtesy clients and the grace period.
- `restart-recovery`: the persistent key, the immediate rebind, the grace period, reclaim, client records and deny-read tracking.
- `write-path`: write permission, WRITE and COMMIT durability, error mapping, the write verifier, create modes, CREATE, and cross-export operations.
- `access-control`: squash per export and host, host allowlists, mode checks on every path, special stateids and session-id secrecy.
- `named-attributes`: Mac named attributes stored as xattrs, the attribute directory type, VERIFY/NVERIFY, and the size limit.
- `nfsv42-extras`: COPY, SEEK, ALLOCATE/DEALLOCATE, READ_PLUS and CLONE.
- `nas-service`: running under OpenRC (configuration, state, logging, runtime toggles, file-descriptor limit) and the cutover order.
- `delivery`: the CI pipeline that tests, builds, records and installs every commit to main without restarting the service.

### Modified Capabilities
None. No specs exist yet.

## Impact

- New: `openspec/specs/<capability>/spec.md` × 15, after archive.
- Rewritten: `docs/features.md` (narrative only), `AGENTS.md` (workflow rule), `openspec/config.yaml` (context and rules).
- Link fixes: `README.md` lines 6, 68 and 159; `docs/GUIDE.md` lines 4 and 40.
- External: `~/projects/agents-setup/skills/tv-port/SKILL.md` and `references/docs.md`.
- No code, no wire behaviour, no NAS deployment.
