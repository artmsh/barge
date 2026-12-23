# Design

## Context

`hooks/reference-transaction` already starts CI in the background once `main` has moved (dk 2031). It comes from the local-ci-hook skill's template.

## Decisions

1. **The refusal sits in `reference-transaction`, state "prepared".** A fast-forward merge runs neither `pre-commit` nor `pre-merge-commit`, `--no-verify` skips both, and `reset`, `branch -f` and `update-ref` run no other hook at all. The prepared state sees them all and can abort. Cost: the working tree of a refused merge is already merged, so the message names the command that puts it back.
2. **A result belongs to a tree, not a commit.** Running `hooks/gate HEAD` on the branch makes the merge instant when the merged tree is the same, and a merge that combines two branches is a new tree and is checked as such.
3. **The gate checks a clone,** as `hooks/ci-main` does, so uncommitted files cannot make a commit pass.
4. **Going back to an ancestor of `main` is always allowed.** A rollback must not wait for tests of an old commit.
5. **The Linux tests run in a QEMU guest on the Mac,** not on the NAS or another host: it takes seconds, needs no credentials, and leaves nothing behind. Its kernel is 6.12, the NAS's, because later ones break leases on rename. The 32-bit build runs under emulation, since Apple's CPUs have no 32-bit mode.
6. **Two guests at a time.** The emulated 32-bit one takes as long as all the other tests, so it runs beside them. The tests run in several processes (`tests/run.py`); the kernel tests one at a time, since the guest's kernel is a single NFS client.
7. **The hook drops the template's version line,** so the skill's `ensure --apply` refuses to replace it instead of removing the gate.

## Risks

- `git -c core.hooksPath=/dev/null` or a merge on the forge's web page passes the gate by; CI on the resulting move of the local `main` still runs the same checks before anything is installed.
- A checkout of a branch older than the hook uses its own `hooks/`, which has no gate.
