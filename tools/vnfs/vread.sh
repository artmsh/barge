#!/bin/zsh
# vread.sh CLIENT — the paper's small-file read benchmark (Figure 6(a)) on the NAS: 1,000 files of 1 KiB read through the kernel client on CLIENT, then
# through vread.py from CLIENT at 1, 4, 16 and 63 files per compound. Compound counts are from barge13's log.
script_dir=${0:A:h}
client=$1; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas-root "test -f $B/vread/f0999" || { python3 "$script_dir/vread.py" make vread 1000 && scp -q -r vread nas-root:$B/ && rm -r vread; }
ssh nas-root "pidof barge13 && echo ALREADY RUNNING; cd /opt/tmp && nohup ./barge13 20490 $B 1 64 > barge13-vread.log 2>&1 &"; sleep 1
count() { ssh nas-root "grep -c COMPOUND /opt/tmp/barge13-vread.log"; }
ssh $client "$S mkdir -p /mnt/barge && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge"
before=$(count); ssh $client "python3 - posix /mnt/barge/vread 1000" < "$script_dir/vread.py"; echo "  $(( $(count) - before )) compounds"
ssh $client "$S umount /mnt/barge || $S umount -f -l /mnt/barge"
for d in 1 4 16 63; do
  before=$(count); ssh $client "python3 - bench 192.168.88.22 vread 1000 $d" < "$script_dir/vread.py"; echo "  $(( $(count) - before )) compounds"
done
ssh nas-root "kill \$(pidof barge13)"
scp -q nas-root:/opt/tmp/barge13-vread.log .
