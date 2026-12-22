#!/bin/sh
# The merge gate: what must hold for a commit to become main. hooks/gate runs it in a clone of its own
# before main moves; run it by hand on a working tree. Every step runs, each with a line "ok" or
# "FAILED" and its output above it; the exit code is 1 when any failed. Nothing is skipped quietly:
# a missing tool fails its step. "gate.sh lint" and "gate.sh test" run half of it.
#   lint: formatting, ruff (ruff.toml), shellcheck, zsh -n, the specs, and all three targets compile
#   test: unit tests and wire tests on this Mac, then in the Linux guest (tools/vm) as aarch64 and as
#         the NAS's own 32-bit ARM build under emulation; the tests of tools/ci
set -u
cd "$(dirname "$0")/../.." || exit 1
what=${1:-all}
out=zig-out/gate
failed=0
step() {
  name=$1; shift
  echo "== $name"
  t=$(date +%s)
  if "$@"; then echo "ok $name ($(($(date +%s) - t)) s)"; else echo "FAILED $name ($(($(date +%s) - t)) s)"; failed=1; fi
}
arm='-Dtarget=arm-linux-musleabi -Dcpu=generic+v7a'
a64=-Dtarget=aarch64-linux-musl
files() { git ls-files -co --exclude-standard -- "$@"; }
scripts() { # the scripts whose first line names the shell $1
  files hooks nas tools tests | while read -r f; do
    [ -f "$f" ] && head -n 1 "$f" | grep -Eq "^#!.*[/ ]$1( |$)" && echo "$f"
  done
}
zig_version() { test "$(zig version)" = 0.17.1; }
ruff_check() { files '*.py' | xargs uvx -q ruff@0.17.8 check -q; }
sh_check() { scripts '(sh|bash)' | xargs uvx -q --from shellcheck-py==0.12.0.1 shellcheck -S warning -e SC1091; }
zsh_check() { scripts zsh | while read -r f; do zsh -n "$f" || exit 1; done; }
build() { p=$1; shift; zig build --prefix "$out/$p" "$@" && zig build test-build --prefix "$out/$p" "$@"; }
wire() { BARGE=$PWD/$1 python3 -m unittest discover -s tests/wire; }
guest() { tools/vm/run.py "$@"; }

if [ "$what" != test ]; then
  step 'zig 0.17.1' zig_version
  step 'zig fmt' zig fmt --check src build.zig build.zig.zon
  step ruff ruff_check
  step shellcheck sh_check
  step 'zsh -n' zsh_check
  step 'openspec validate' openspec validate --all --strict --no-interactive
fi
step 'build mac' build mac
step 'build aarch64-linux' build a64 $a64
# shellcheck disable=SC2086  # two options
step 'build arm-linux (the NAS)' build arm $arm
if [ "$what" != lint ]; then
  step 'unit mac' zig build test
  step 'tools/ci tests' python3 -m unittest discover -s tools/ci -p 'test_*.py'
  step 'wire mac' wire $out/mac/bin/barge
  step 'unit aarch64-linux' guest . "cd /ext4 && /host/$out/a64/bin/test"
  step 'wire aarch64-linux' guest --timeout 600 . "BARGE=/host/$out/a64/bin/barge TMPDIR=/ext4 PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests/wire"
  step 'unit arm-linux' guest --tcg . "cd /ext4 && /host/$out/arm/bin/test"
fi
[ $failed = 0 ] && echo 'gate: passed'
exit $failed
