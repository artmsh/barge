#!/bin/sh
# Installs the artifact tools/ci/check.sh built (nas/bin/barge) on the NAS through tools/ci/deploy.py,
# never restarting the service. The install sequence must grow: it is kept in
# $LOCAL_CI_STATE/sequence (~/.local/state/barge-ci) and starts after 38, the last one the Forgejo
# runner's run numbers gave (2026-12-17, by hand).
set -eu
cd "$(dirname "$0")/../.."
rev=${REV:-$(git rev-parse HEAD)}
state=${LOCAL_CI_STATE:-$HOME/.local/state/barge-ci}
mkdir -p "$state"
seq=$(( $(cat "$state/sequence" 2>/dev/null || echo 38) + 1 ))
secretspec run --profile default --reason "Install tested barge main artifact" --provider env -- \
  python3 tools/ci/deploy.py --sha "$rev" --sequence "$seq"
echo "$seq" >"$state/sequence"
