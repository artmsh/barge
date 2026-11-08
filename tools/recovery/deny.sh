#!/bin/zsh
# deny.sh CLIENT — a protocol client on the Mac holds other.txt open denying reads; barge11 is killed and started again;
# CLIENT then mounts and reads deleg.txt, and has to wait out the grace period barge.deny asks for
script_dir=${0:A:h}
client=$1; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas-root "printf 'first version\n' > $B/deleg.txt; printf 'other\n' > $B/other.txt; rm -f /opt/tmp/barge.deny; pidof barge11 && echo ALREADY RUNNING"
ssh nas-root "cd /opt/tmp && nohup ./barge11 20490 $B 1 64 > barge11-deny1.log 2>&1 &"; sleep 1
python3 "$script_dir/reclaim.py" hold 192.168.88.22 other.txt & holder=$!
until ssh nas-root "test -f /opt/tmp/barge.deny"; do kill -0 $holder 2>/dev/null || { ssh nas-root "kill \$(pidof barge11)"; echo "reclaim.py hold exited"; exit 1; }; sleep 2; done; ssh nas-root "echo barge.deny: \$(cat /opt/tmp/barge.deny)"
ssh nas-root "kill \$(pidof barge11)"; kill $holder; sleep 1
ssh nas-root "cd /opt/tmp && nohup ./barge11 20490 $B 1 64 > barge11-deny2.log 2>&1 &"; sleep 1; ssh nas-root "head -2 /opt/tmp/barge11-deny2.log"
ssh $client "$S mkdir -p /mnt/barge && t=\$(date +%s.%N) && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && echo \"mount took \$(echo \"\$(date +%s.%N) - \$t\" | bc) s\" && t=\$(date +%s.%N) && cat /mnt/barge/deleg.txt && echo \"cat took \$(echo \"\$(date +%s.%N) - \$t\" | bc) s\"; $S umount /mnt/barge || $S umount -f -l /mnt/barge"
sleep 31; ssh nas-root "kill \$(pidof barge11); ls /opt/tmp/barge.deny 2>&1"
scp -q nas-root:/opt/tmp/barge11-deny1.log nas-root:/opt/tmp/barge11-deny2.log .
