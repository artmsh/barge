#!/bin/bash
# Part 3, exercise 5: READs the Mac sends per file for one set of mount options,
# beside what nfs_buf_read_rpc predicts for the sizes the mount actually got.
# usage: tools/benchmarks/read_counts.sh <barge binary> <port> <export dir> <mount opts> [file...]
# e.g.   tools/benchmarks/read_counts.sh zig-out/bin/barge 20500 /tmp/exp rsize=65536,wsize=262144
# Default files: every regular file at the top of the export dir.
# Starts its own server on <port> (stderr -> log), mounts with soft,retrycnt=1, reads
# each file once with cat, unmounts, and kills only the server it started.
#   prediction: biosize = trunc_page(max(rsize, wsize))           (mountnfs)
#               buffers = ceil(size / biosize), at least 1         (nfs_buf_get: always biosize)
#               READs   = buffers * ceil(biosize / rsize)          (nfs_buf_read_rpc, no EOF check)
# rsize/wsize are the Current mount parameters (nfsstat -m), i.e. after the server's clamps.
set -u
BIN=$1 PORT=$2 EXP=$3 OPTS=$4; shift 4
FILES=("$@")
if [ ${#FILES[@]} -eq 0 ]; then
  for p in "$EXP"/*; do [ -f "$p" ] && FILES+=("$(basename "$p")"); done
fi
PAGE=$(sysctl -n hw.pagesize)
LOG=$(mktemp) MNT=$(mktemp -d)
"$BIN" "$PORT" "$EXP" 2> "$LOG" & SP=$!
cleanup() { umount "$MNT" 2>/dev/null; kill $SP 2>/dev/null; wait $SP 2>/dev/null; rm -rf "$LOG" "$MNT"; }
trap cleanup EXIT
sleep 1
mount_nfs -o "vers=4.1,port=$PORT,soft,retrycnt=1,$OPTS" 127.0.0.1:/ "$MNT" || exit 1
P=$(nfsstat -m "$MNT" | grep -o 'rsize=[0-9]*,wsize=[0-9]*' | tail -1)
R=${P#rsize=}; R=${R%%,*}; W=${P##*wsize=}
BIO=$(( (R > W ? R : W) / PAGE * PAGE )); [ $BIO -ge $PAGE ] || BIO=$PAGE
echo "$P biosize=$BIO"
printf '%-12s %12s %9s %9s\n' file bytes measured predicted
for f in "${FILES[@]}"; do
  size=$(stat -f %z "$EXP/$f")
  b=$(grep -c 'READ "' "$LOG"); cat "$MNT/$f" > /dev/null; a=$(grep -c 'READ "' "$LOG")
  bufs=$(( (size + BIO - 1) / BIO )); [ $bufs -ge 1 ] || bufs=1
  printf '%-12s %12d %9d %9d\n' "$f" "$size" $((a - b)) $((bufs * ((BIO + R - 1) / R)))
done
