#!/bin/sh
# Installs the artifact tools/ci/check.sh built (nas/bin/barge) on the NAS through tools/ci/deploy.py,
# never restarting the service, while REV is still main's head. The install sequence must grow: it is
# kept in $LOCAL_CI_STATE/sequence (~/.local/state/barge-ci) and starts after 38, the last one the
# Forgejo runner's run numbers gave (2026-12-17, by hand).
# Exit 3: nothing was installed, because main or the NAS is ahead. The sequence is then not used up.
set -eu
cd "$(dirname "$0")/../.."
rev=${REV:-$(git rev-parse HEAD)}
state=${LOCAL_CI_STATE:-$HOME/.local/state/barge-ci}
# hooks/ci-main runs this in a clone; GIT_REPO is the repository whose main moved
repo=${GIT_REPO:-$(git rev-parse --path-format=absolute --git-common-dir)}
head=$(git --git-dir="$repo" rev-parse --verify refs/heads/main)
if [ "$rev" != "$head" ]; then
  echo "install.sh: $rev not installed: main is at $head by now"
  exit 3
fi
mkdir -p "$state"
seq=$(( $(cat "$state/sequence" 2>/dev/null || echo 38) + 1 ))
rc=0
secretspec run --profile default --reason "Install tested barge main artifact" --provider env -- \
  python3 tools/ci/deploy.py --sha "$rev" --sequence "$seq" --main-repo "$repo" || rc=$?
if [ "$rc" = 4 ]; then
  echo "install.sh: $rev not installed: main moved during staging"
  exit 3
fi
[ $rc != 3 ] || echo "install.sh: $rev not installed: write the NAS's sequence to $state/sequence, then run this again"
[ $rc = 0 ] || exit $rc
echo "$seq" >"$state/sequence"
