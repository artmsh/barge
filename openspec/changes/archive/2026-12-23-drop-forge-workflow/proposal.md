## Why

The repository lives on GitHub, whose `main` dropped the Forgejo workflow on 2026-12-07 along with the runner behind it. What the workflow still did, the installer's tests with Linux tools, the merge gate does in its Linux guest before a commit reaches `main`.

## What Changes

- No forge runs checks. The merge gate and CI on the author's Mac run all of them, the installer's tests with Linux tools included.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `delivery`: "CI gates on tests" and "Resilient install" no longer name a workflow.

## Impact

- `tools/ci/test_data.py` (DL-03), docs/qa/scenarios.md, README.md, nas/openrc/README.md.
- A pull request is not checked until it is merged on the Mac.
