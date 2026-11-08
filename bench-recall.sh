#!/bin/zsh
# bench-recall.sh BIN CLIENT — BIN on the NAS; CLIENT mounts and reads deleg.txt, the NAS appends a line, CLIENT reads it every 20 s for a minute
set -e
bin=$1; client=$2; sudo=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
ssh nas-root "printf 'first version\n' > /mnt/HD/HD_a2/Public/barge-bench/deleg.txt; cd /opt/tmp && nohup ./$bin 20490 /mnt/HD/HD_a2/Public/barge-bench 1 64 > $bin.log 2>&1 &"
sleep 1.5
ssh $client "$sudo mkdir -p /mnt/barge && $sudo mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && for i in 1 2 3; do cat /mnt/barge/deleg.txt; done"
ssh nas-root "python3 -c \"
import time; t = time.monotonic()
with open('/mnt/HD/HD_a2/Public/barge-bench/deleg.txt', 'a') as f: f.write('second version\n')
print(f'the NAS appended a line in {(time.monotonic() - t) * 1000:.0f} ms')\""
ssh $client "for t in 0 20 40 60; do sleep \$(( t ? 20 : 0 )); echo \"t=\$t s: \$(cat /mnt/barge/deleg.txt | tr '\n' ' ')\"; done"
ssh $client "$sudo umount /mnt/barge"
sleep 0.5
ssh nas-root "cd /opt/tmp; grep -n 'OPEN \|delegation\|lease on\|CB_RECALL\|callback reply\|DELEGRETURN\|CLOSE' $bin.log | sed 's/ owner [^ ]*//'; kill \$(pidof $bin)"
