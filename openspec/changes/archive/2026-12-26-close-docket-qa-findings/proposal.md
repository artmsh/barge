# Proposal

## Why

The latest QA review found several edge cases where restart state, delegation recall, response sizing, transport backpressure, and export identity can produce stale data, lost writes, or leaked state. These are reproducible in unit and simulator tests and should be fixed before the next NAS deployment.

## What Changes

- Make boot-state updates monotonic and truncate stale contents.
- Keep mutating operations from running when their replies cannot fit.
- Bound callback writers under the same stalled-client deadline as shared replies.
- Serialize writes to one named attribute and rotate the write verifier on filesystem write failures.
- Treat NAS rename notifications as recalls even when ctime is coarse, preserve stale-handle answers, and keep export numbers stable across single-tree/table mode changes.
- Refine directory prechecks and add regression tests for reclaim guards, response sizing, FIFO reads, named-attribute races, and delegation edge cases.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `restart-recovery`: boot numbers remain strictly increasing and persisted without stale trailing bytes.
- `delegations`: reclaim and rename/change guards preserve cache coherency under coarse timestamps.
- `read-path`: mutating compounds are refused before side effects when the response is too small, and stale handles remain stale on metadata reads.
- `write-path`: filesystem write failures rotate the verifier and named-attribute writes are serialized.
- `file-handles`: export numbers remain associated with paths across mode changes.
- `nas-service`: callback backpressure uses the stalled-connection deadline.

## Impact

Affected Zig server modules include recovery, compound dispatch, transport, delegations, named attributes, filesystem handle resolution, exports, and their unit tests. No wire format changes are intended.

Also address dk 30 and 2138 by preserving macOS access errors and pruning obsolete NAS releases. Update the CI hook and protect publication against a concurrent main move.
