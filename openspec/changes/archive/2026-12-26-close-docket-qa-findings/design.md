# Design

## Context

The server executes operations directly into a bounded compound reply buffer. Delegations compare a recorded inode snapshot and use a shared change table. Export handles carry a one-byte persistent export number.

## Decisions

1. Write `barge.boot` at offset zero and truncate it to the bytes written. Return an explicit exhaustion error at the maximum number instead of wrapping.
2. Add a conservative reply-room preflight for operations that can mutate state. The existing error path remains for non-mutating operations and unexpected reply growth.
3. Count callback writes as held output so the existing `SO_SNDTIMEO` and stalled check close a client that stops reading.
4. Use striped locks keyed by inode for whole-value named-attribute updates, including renames, independently of delegation tracking.
5. Make rename notifications unconditional recalls unless a holder change is active. Let unsquashed operations reach the kernel for sticky-bit and ACL decisions while retaining the mode precheck for squashed identities.
6. Compare the inode and device of the opened macOS descriptor to the handle and export. Preserve the PUTFH link-count check and distinguish permission denial.
7. Persist single-tree export paths through `barge.numbers` using the same numbering machinery as table mode.
8. Pin main with a verify-only Git transaction during publication. Prune after publication using inode comparisons under the deployment lock.
9. Limit the XDR writer to the negotiated cache body size for cached compounds (dk 2285).

## Risks

The reply preflight may reject an operation earlier than necessary for unusually small negotiated responses. Its threshold is chosen above the largest fixed mutating result and below normal session sizes. Persistent numbering creates `barge.numbers` for single-tree deployments, which is intentional so mode switches cannot retarget old handles.
