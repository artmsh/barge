#!/bin/bash
# Part 3, exercise 5: READs the Mac sends per file for one set of mount options.
# usage: tools/read_counts.sh <barge binary> <port> <export dir> <mount opts> [file...]
# e.g.   tools/read_counts.sh zig-out/bin/barge 20500 /tmp/exp rsize=65536,wsize=1048576 small.txt
# Prints rsize/wsize from `nfsstat -m` (the Current mount parameters line) and the
# number of READ lines barge logged per file, each file read once on a fresh mount.
set -u
BIN=$1 PORT=$2 EXP=$3 OPTS=$4; shift 4
FILES=("$@"); [ ${#FILES[@]} -gt 0 ] || FILES=(small.txt img.bin big.bin)
LOG=$(mktemp) MNT=$(mktemp -d)
"$BIN" "$PORT" "$EXP" 2> "$LOG" & SP=$!
trap 'umount "$MNT" 2>/dev/null; kill $SP 2>/dev/null; rm -rf "$LOG" "$MNT"' EXIT
sleep 1
mount_nfs -o "vers=4.1,port=$PORT,soft,retrycnt=1,$OPTS" 127.0.0.1:/ "$MNT" || exit 1
nfsstat -m "$MNT" | grep -o 'rsize=[0-9]*,wsize=[0-9]*' | tail -1
for f in "${FILES[@]}"; do
  b=$(grep -c 'READ "' "$LOG"); cat "$MNT/$f" > /dev/null; a=$(grep -c 'READ "' "$LOG")
  echo "$f: $((a - b)) READs"
done
