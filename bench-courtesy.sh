#!/bin/zsh
# bench-courtesy.sh CLIENT LEASE — barge-ex7-1 on the NAS (port 20490, LEASE-second lease), exercised from the Linux host CLIENT:
#   courtesy.py ninth, renew, ten (protocol clients), then a hard mount whose reader goes silent for 8 s (pause-reader.py).
# Take /opt/tmp/.barge-bench-lock first; build with  zig build -Doptimize=ReleaseSafe -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a --prefix DIR
# and copy DIR/bin/barge to nas:/opt/tmp/barge-ex7-1.
set -e
client=$1; lease=$2; mnt=/mnt/barge-ex7-1
scp -q pause-reader.py $client:/tmp/pause-reader-ex7-1.py
scp -q courtesy.py $client:/tmp/courtesy-ex7-1.py
pid=$(ssh nas "cd /opt/tmp && nohup ./barge-ex7-1 20490 /mnt/HD/HD_a2/Public/barge-bench 1 64 $lease > barge-ex7-1.log 2>&1 & echo \$!")
sleep 1.5
for phase in ninth renew ten; do
  sleep $((lease + 3)) # the previous phase's clients go courtesy
  echo "== courtesy.py $phase"
  ssh nas "wc -l < /opt/tmp/barge-ex7-1.log"
  ssh $client "python3 /tmp/courtesy-ex7-1.py 192.168.88.22 20490 big.bin $lease $phase"
done
echo "== hard mount, reader silent for 8 s"
ssh nas "wc -l < /opt/tmp/barge-ex7-1.log"
ssh $client "mkdir -p $mnt && mount -t nfs -o vers=4.1,port=20490,rsize=1048576,wsize=1048576 192.168.88.22:/ $mnt && python3 /tmp/pause-reader-ex7-1.py $mnt/big256.bin 8; umount $mnt; rmdir $mnt"
sleep 0.5
ssh nas "kill $pid"
