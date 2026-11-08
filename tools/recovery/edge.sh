#!/bin/zsh
# edge.sh CLIENT — §8.4.3's first edge condition, staged: CLIENT holds deleg.txt open and reads it every second while a holder
# on the Mac keeps other.txt open and takes 30 s to finish its reclaims; barge is killed, CLIENT's record is removed, as the laundromat would have removed it had
# CLIENT's lease expired during a partition, and barge is started again. CLIENT's reclaim meets the holder's record and not its own.
script_dir=${0:A:h}
client=$1; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas-root "printf 'first version\n' > $B/deleg.txt; printf 'other\n' > $B/other.txt; pidof barge12 && echo ALREADY RUNNING"
ssh nas-root "cd /opt/tmp && nohup ./barge12 20490 $B 1 64 > barge12-edge1.log 2>&1 &"; sleep 1
python3 "$script_dir/records.py" hold 192.168.88.22 other.txt 30 & holder=$!
until ssh nas-root "test -f /opt/tmp/barge.deny"; do kill -0 $holder 2>/dev/null || { ssh nas-root "kill \$(pidof barge12)"; echo "records.py hold exited"; exit 1; }; sleep 2; done
ssh $client "$S dmesg -C; $S mkdir -p /mnt/barge && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && cat /mnt/barge/deleg.txt > /dev/null"
ssh $client "python3 - /mnt/barge/deleg.txt 40" < "$script_dir/../delegations/reader.py" > reader.out &
reader=$!
sleep 5
ssh nas-root "kill \$(pidof barge12); cd /opt/tmp/barge.clients && grep -l 'Linux NFSv4.1' * | xargs rm -v"; echo "barge killed"
sleep 2
ssh nas-root "cd /opt/tmp && nohup ./barge12 20490 $B 1 64 > barge12-edge2.log 2>&1 &"; sleep 1; ssh nas-root "sed -n 2p /opt/tmp/barge12-edge2.log"
wait $reader
ssh $client "$S umount /mnt/barge || $S umount -f -l /mnt/barge; mountpoint -q /mnt/barge && echo STILL MOUNTED; $S dmesg | grep -i nfs | tail -5"
kill $holder; sleep 1; ssh nas-root "kill \$(pidof barge12)"
scp -q nas-root:/opt/tmp/barge12-edge1.log nas-root:/opt/tmp/barge12-edge2.log .
cat reader.out
