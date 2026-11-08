#!/bin/zsh
# grace.sh CLIENT — deny.sh's holder, kept alive across the restart: it reclaims its open and finishes, and the grace period
# ends there. CLIENT then mounts and reads deleg.txt, and waits for that instead of a full lease.
script_dir=${0:A:h}
client=$1; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas-root "printf 'first version\n' > $B/deleg.txt; printf 'other\n' > $B/other.txt; pidof barge12 && echo ALREADY RUNNING"
ssh nas-root "cd /opt/tmp && nohup ./barge12 20490 $B 1 64 > barge12-grace1.log 2>&1 &"; sleep 1; ssh nas-root "sed -n 2p /opt/tmp/barge12-grace1.log"
python3 "$script_dir/records.py" hold 192.168.88.22 other.txt & holder=$!
until ssh nas-root "test -f /opt/tmp/barge.deny"; do kill -0 $holder 2>/dev/null || { ssh nas-root "kill \$(pidof barge12)"; echo "records.py hold exited"; exit 1; }; sleep 2; done
ssh nas-root "echo barge.deny: \$(cat /opt/tmp/barge.deny); echo records: \$(ls /opt/tmp/barge.clients | wc -l)"
ssh nas-root "kill \$(pidof barge12)"; sleep 1
ssh nas-root "cd /opt/tmp && nohup ./barge12 20490 $B 1 64 > barge12-grace2.log 2>&1 &"; sleep 1; ssh nas-root "sed -n 2p /opt/tmp/barge12-grace2.log"
sleep 2
ssh $client "$S mkdir -p /mnt/barge && t=\$(date +%s.%N) && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && echo \"mount took \$(echo \"\$(date +%s.%N) - \$t\" | bc) s\" && t=\$(date +%s.%N) && cat /mnt/barge/deleg.txt && echo \"cat took \$(echo \"\$(date +%s.%N) - \$t\" | bc) s\"; $S umount /mnt/barge || $S umount -f -l /mnt/barge"
kill $holder; sleep 1; ssh nas-root "kill \$(pidof barge12); echo records: \$(ls /opt/tmp/barge.clients | wc -l)"
scp -q nas-root:/opt/tmp/barge12-grace1.log nas-root:/opt/tmp/barge12-grace2.log .
