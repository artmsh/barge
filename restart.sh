#!/bin/zsh
# restart.sh CLIENT — the handle CLIENT's kernel holds for deleg.txt, across barge10 restarts: same key, then a new one
client=$1; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas-root "printf 'first version\n' > $B/deleg.txt"
fh='python3 -c "
import ctypes, struct
libc = ctypes.CDLL(None); buf = ctypes.create_string_buffer(8 + 128); struct.pack_into(\"I\", buf, 0, 128); m = ctypes.c_int()
assert libc.name_to_handle_at(-100, b\"/mnt/barge/deleg.txt\", buf, ctypes.byref(m), 0) == 0
n, t = struct.unpack_from(\"Ii\", buf, 0); print(n, buf.raw[8:8 + n].hex())"'
once() {
  pid=$(ssh nas-root "cd /opt/tmp && nohup ./barge10 20490 $B 1 64 > barge10-restart.log 2>&1 & echo \$!"); sleep 1
  ssh $client "$S mkdir -p /mnt/barge && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && echo \"$1: \$($fh)\"; $S umount /mnt/barge"
  ssh nas-root "kill $pid"; sleep 1
}
once "first run    "
once "restarted    "
ssh nas-root "mv /opt/tmp/barge.key /opt/tmp/barge.key.kept"
once "new key      "
ssh nas-root "ls -l /opt/tmp/barge.key | cut -c1-10; mv /opt/tmp/barge.key.kept /opt/tmp/barge.key"
