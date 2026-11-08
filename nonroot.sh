#!/bin/zsh
# nonroot.sh CLIENT — barge10 as uid 65534 on the NAS, no CAP_DAC_READ_SEARCH; CLIENT mounts and reads deleg.txt
client=$1; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas-root "printf 'first version\n' > $B/deleg.txt; chmod 644 $B/deleg.txt; rm -rf /opt/tmp/p10nobody; mkdir /opt/tmp/p10nobody; cp /opt/tmp/barge10 /opt/tmp/p10nobody/; chown -R 65534:65534 /opt/tmp/p10nobody
cd /opt/tmp/p10nobody && nohup python3 -c \"import os; os.setgid(65534); os.setuid(65534); os.execv('./barge10', ['barge10', '20490', '$B', '1', '64'])\" > barge10-nonroot.log 2>&1 &"
sleep 1.5
ssh $client "$S mkdir -p /mnt/barge; timeout 20 $S mount -t nfs -o vers=4.1,port=20490,soft,timeo=50,retrans=1 192.168.88.22:/ /mnt/barge; echo \"mount: \$?\"; mountpoint -q /mnt/barge && { cat /mnt/barge/deleg.txt; $S umount /mnt/barge; }"
sleep 0.5
ssh nas-root "cd /opt/tmp/p10nobody; head -1 barge10-nonroot.log | cut -c1-60; grep -c . barge10-nonroot.log; grep 'stale\|GETATTR\|LOOKUP\|noent' barge10-nonroot.log | sort | uniq -c | head; kill \$(pidof barge10); sleep 0.3; rm -rf /opt/tmp/p10nobody"
