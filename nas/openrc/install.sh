#!/bin/sh
# Manual install uses the same verified atomic promotion as CI. Never restarts NFS.
set -eu
cd "$(dirname "$0")/../.."
test "$(zig version)" = 0.17.1
git diff --quiet HEAD -- src build.zig nas/openrc tools/ci
zig build test
zig build -Doptimize=ReleaseSafe -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a --prefix nas
sha=$(git rev-parse HEAD)
python3 tools/ci/artifact.py nas/bin/barge "$sha"
# CI uses workflow run_number; manual installs use the next installed sequence.
sequence=$(ssh nas-root 'cat /usr/local/lib/barge/sequence 2>/dev/null || cat /usr/local/bin/barge.sequence 2>/dev/null || echo 0')
secretspec run --profile default --reason "Install manually verified barge artifact" --provider env -- python3 tools/ci/deploy.py --sha "$sha" --sequence "$((sequence + 1))"
