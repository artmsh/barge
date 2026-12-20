#!/bin/sh
# barge's checks and the NAS artifact: the pinned Zig, formatting, regressions, the tools/ci unit tests,
# then the ReleaseSafe arm-linux-musleabi build with its provenance (nas/bin/barge.json) for REV
# (default HEAD). hooks/ci-main runs it on every move of main, then tools/ci/install.sh.
set -eu
cd "$(dirname "$0")/../.."
rev=${REV:-$(git rev-parse HEAD)}
test "$(zig version)" = 0.17.1
zig fmt --check src build.zig build.zig.zon
zig build test
python3 -m unittest discover -s tools/ci -p 'test_*.py'
zig build -Doptimize=ReleaseSafe -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a --prefix nas
python3 tools/ci/artifact.py nas/bin/barge "$rev"
