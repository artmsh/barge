#!/bin/sh
# barge's checks and the NAS artifact: the merge gate (tools/ci/gate.sh: lint, builds, every test),
# then the ReleaseSafe arm-linux-musleabi build with its provenance (nas/bin/barge.json) for REV
# (default HEAD). hooks/ci-main runs it on every move of main, then tools/ci/install.sh.
set -eu
cd "$(dirname "$0")/../.."
. tools/ci/cache.sh
rev=${REV:-$(git rev-parse HEAD)}
tools/ci/gate.sh
zig build -Doptimize=ReleaseSafe -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a --prefix nas
python3 tools/ci/artifact.py nas/bin/barge "$rev"
