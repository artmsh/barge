#!/bin/sh
# The merge gate: what must hold for a commit to become main. hooks/gate runs it in a clone of its own
# before main moves; run it by hand on a working tree. Every step runs, each with a line "ok" or
# "FAILED" and its output above it; the exit code is 1 when any failed. Nothing is skipped quietly:
# a missing tool fails its step, and so does a test run that ends without a count of tests that
# passed (none found, all skipped, a guest that did not boot). "gate.sh lint" and "gate.sh test" run half of it.
#   lint: formatting, ruff (ruff.toml), shellcheck, zsh -n, the specs, and all three targets compile
#   test: unit tests, wire tests and the tests of tools/ci on this Mac; then in the Linux guest
#         (tools/vm) as aarch64 with the kernel client's tests too, and, at the same time in a guest under
#         emulation, unit and wire tests as the NAS's own 32-bit ARM ReleaseSafe build
set -u
cd "$(dirname "$0")/../.." || exit 1
. tools/ci/cache.sh
what=${1:-all}
out=zig-out/gate
failed=0
behind=0
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT; trap 'exit 143' TERM
ended() { # NAME EXIT-CODE SECONDS
  if [ "$2" = 0 ]; then echo "ok $1 ($3 s)"; else echo "FAILED $1 ($3 s)"; failed=1; fi
}
step() {
  name=$1; shift
  echo "== $name"
  t=$(date +%s)
  "$@"
  ended "$name" $? $(($(date +%s) - t))
}
later() { # as step, but beside the steps that follow; collect prints it
  behind=$((behind + 1))
  echo "$1" >"$tmp/name$behind"; shift
  (t=$(date +%s); "$@" >"$tmp/out$behind" 2>&1; echo "$? $(($(date +%s) - t))" >"$tmp/end$behind") &
}
collect() {
  wait
  i=0
  while [ $i -lt $behind ]; do
    i=$((i + 1)) rc=1 s='?'
    name=$(cat "$tmp/name$i")
    echo "== $name"
    cat "$tmp/out$i"
    read -r rc s <"$tmp/end$i"
    ended "$name" "$rc" "$s"
  done
}
arm='-Dtarget=arm-linux-musleabi -Dcpu=generic+v7a -Doptimize=ReleaseSafe'
a64=-Dtarget=aarch64-linux-musl
files() { git ls-files -co --exclude-standard -- "$@"; }
scripts() { # the scripts whose first line names the shell $1
  files hooks nas tools tests | while read -r f; do
    [ -f "$f" ] && head -n 1 "$f" | grep -Eq "^#!.*[/ ]$1( |$)" && echo "$f"
  done
}
each() { # COMMAND... with the files listed on standard input; none is a failure
  cat >"$tmp/files"
  [ -s "$tmp/files" ] || { echo 'gate.sh: no file to check'; return 1; }
  xargs "$@" <"$tmp/files"
}
zig_version() { test "$(zig version)" = 0.17.1; }
ruff_check() { files '*.py' | each uvx -q ruff@0.17.8 check -q; }
sh_check() { scripts '(sh|bash)' | each uvx -q --from shellcheck-py==0.12.0.1 shellcheck -S warning -e SC1091; }
zsh_check() { scripts zsh | each -n 1 zsh -n; }
build() { p=$1; shift; zig build --prefix "$out/$p" "$@" && zig build test-build --prefix "$out/$p" "$@"; }
# A test command passes with exit code 0 and, as tests/run.py and Zig's own runner end, a last line that counts
# at least one test that passed. All it printed is shown only when it did not.
tested() {
  log=$(mktemp "$tmp/log.XXXXXX")
  "$@" >"$log" 2>&1
  rc=$?
  if [ $rc = 0 ] && tail -n 1 "$log" | grep -Eq '^(All [1-9][0-9]* tests passed\.|[1-9][0-9]* passed; [0-9]+ skipped; 0 failed\.)$'; then
    grep -E '^(run\.py:|skipped) ' "$log"
    tail -n 1 "$log"
  else
    cat "$log"
    echo "gate.sh: exit code $rc, or no test that passed on the last line"
    return 1
  fi
}
unit() { (cd "$tmp" && "$1"); }
guest() { tools/vm/run.py "$@"; }
# In the guest: a server on its own disk starts in 0.01 s, one on /host, whose files come from the Mac, in 0.4 s.
guest_suite() { # BUILD DIR JOBS RUN.PY-OPTIONS...
  bin=/host/$out/$1/bin/barge dir=$2 jobs=$3; shift 3
  guest --timeout 600 "$@" . "cp $bin /ext4/barge && BARGE=/ext4/barge TMPDIR=/ext4 PYTHONDONTWRITEBYTECODE=1 python3 tests/run.py -j $jobs --timeout 570 $dir"
}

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
# shellcheck disable=SC2086  # three options
step 'build arm-linux (the NAS)' build arm $arm
if [ "$what" != lint ]; then
  later 'unit arm-linux' tested guest --tcg . "cd /ext4 && /host/$out/arm/bin/test"
  later 'wire arm-linux' tested guest_suite arm tests/wire 6 --tcg --cpus 6
  step 'unit mac' tested unit "$PWD/$out/mac/bin/test"
  step 'tools/ci tests' tested python3 tests/run.py tools/ci
  step 'wire mac' tested env "BARGE=$PWD/$out/mac/bin/barge" python3 tests/run.py tests/wire
  step 'unit aarch64-linux' tested guest . "cd /ext4 && /host/$out/a64/bin/test"
  step 'wire aarch64-linux' tested guest_suite a64 tests/wire 8
  # one at a time: the guest's kernel is one NFS client, which confuses servers that start and stop side by side
  step 'kernel aarch64-linux' tested guest_suite a64 tests/kernel 1
  step 'tools/ci tests in Linux' tested guest . "PYTHONDONTWRITEBYTECODE=1 python3 tests/run.py tools/ci"
  collect
fi
[ $failed = 0 ] && echo 'gate: passed'
exit $failed
