#!/bin/zsh
# reboot.sh BIN CLIENT DOWN [change] — CLIENT holds deleg.txt open and reads it every second for 40 s; at 5 s barge
# is killed and DOWN s later started again with the same key. change: deleg.txt is rewritten on the NAS while barge is down.
script_dir=${0:A:h}
bin=$1; client=$2; down=$3; what=${4:-none}; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
start() { # start BIN logging to $1, retrying while the port is taken; never leave the client without a server for long
  for try in 1 2 3 4 5 6 7 8 9 10; do
    ssh nas-root "cd /opt/tmp && nohup ./$bin 20490 $B 1 64 > $1 2>&1 &"; sleep 0.5
    ssh nas-root "grep -q 'barge: NFSv4.1' /opt/tmp/$1 && pidof $bin > /dev/null" && { echo "started $bin ($1), try $try"; return 0; }
    ssh nas-root "cat /opt/tmp/$1 | head -1"; sleep 2
  done; return 1
}
ssh nas-root "printf 'first version\n' > $B/deleg.txt; pidof $bin && echo ALREADY RUNNING"
start $bin-boot1.log || exit 1
ssh $client "$S dmesg -C; $S mkdir -p /mnt/barge && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && cat /mnt/barge/deleg.txt > /dev/null"
ssh $client "python3 - /mnt/barge/deleg.txt 40" < "$script_dir/../delegations/reader.py" > reader.out &
reader=$!
sleep 5
ssh nas-root "kill \$(pidof $bin)"; echo "barge killed"
if [[ $what == change ]]; then ssh nas-root "printf 'second version\n' > $B/deleg.txt"; echo "deleg.txt rewritten"; fi
sleep $down
start $bin-boot2.log
wait $reader
ssh $client "$S umount /mnt/barge || $S umount -f -l /mnt/barge; mountpoint -q /mnt/barge && echo STILL MOUNTED; $S dmesg | grep -i nfs | tail -5"
ssh nas-root "kill \$(pidof $bin)"
scp -q nas-root:/opt/tmp/$bin-boot1.log nas-root:/opt/tmp/$bin-boot2.log .
cat reader.out
