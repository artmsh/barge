#!/bin/zsh
# bench-opens.sh BIN CLIENT N — BIN on the NAS; CLIENT opens, reads and closes deleg.txt N times; count what reached the server
bin=$1; client=$2; n=$3; sudo=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
ssh nas-root "printf 'first version\n' > /mnt/HD/HD_a2/Public/barge-bench/deleg.txt; cd /opt/tmp && nohup ./$bin 20490 /mnt/HD/HD_a2/Public/barge-bench 1 64 > $bin.log 2>&1 &"
sleep 1.5
ssh $client "$sudo mkdir -p /mnt/barge && $sudo mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && cat /mnt/barge/deleg.txt > /dev/null && python3 -c \"
import time
t = time.monotonic()
for _ in range($n):
    with open('/mnt/barge/deleg.txt', 'rb') as f: f.read()
d = time.monotonic() - t
print(f'$n opens: {d:.3f} s, {d / $n * 1e6:.0f} us each')\"; $sudo umount /mnt/barge"
sleep 0.5
ssh nas-root "cd /opt/tmp; kill \$(pidof $bin); echo \$(grep -c 'COMPOUND' $bin.log) compounds, \$(grep -c 'OPEN \"/deleg.txt\" claim' $bin.log) OPEN, \$(grep -c 'CLOSE \"/deleg.txt\"' $bin.log) CLOSE, \$(grep -c 'READ \"/deleg.txt\"' $bin.log) READ, \$(grep -c 'GETATTR \"/deleg.txt\"' $bin.log) GETATTR, \$(grep -c 'ACCESS \"/deleg.txt\"' $bin.log) ACCESS"
