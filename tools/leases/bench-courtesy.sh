#!/bin/zsh
# bench-courtesy.sh BIN CLIENT LEASE — BIN on the NAS (port 20490, LEASE-second lease), exercised from the Linux host CLIENT:
#   courtesy.py ninth, renew, ten (protocol clients), then a hard mount whose reader goes silent for 8 s (pause-reader.py).
# Take /opt/tmp/.barge-bench-lock first. Build with  zig build -Doptimize=ReleaseSafe -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a --prefix DIR
# and copy DIR/bin/barge to nas-root:/opt/tmp/BIN.
script_dir=${0:A:h}
set -e
bin=$1; client=$2; lease=$3; mnt=/mnt/barge-courtesy; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
scp -q "$script_dir/pause-reader.py" $client:/tmp/pause-reader-courtesy.py
scp -q "$script_dir/courtesy.py" $client:/tmp/courtesy.py
pid=$(ssh nas-root "cd /opt/tmp && nohup ./$bin 20490 /mnt/HD/HD_a2/Public/barge-bench 1 64 $lease > $bin-courtesy.log 2>&1 & echo \$!")
sleep 1.5
for phase in ninth renew ten; do
  sleep $((lease + 3)) # the previous phase's clients go courtesy
  echo "== courtesy.py $phase"
  ssh $client "python3 /tmp/courtesy.py 192.168.88.22 20490 big.bin $lease $phase"
done
echo "== hard mount, reader silent for 8 s"
ssh $client "$S mkdir -p $mnt && $S mount -t nfs -o vers=4.1,port=20490,rsize=1048576,wsize=1048576 192.168.88.22:/ $mnt && python3 /tmp/pause-reader-courtesy.py $mnt/big256.bin 8; $S umount $mnt; $S rmdir $mnt"
sleep 0.5
ssh nas-root "grep -n 'courtesy\|expired\|resource\|badsession\|EXCHANGE_ID\|-> stale' /opt/tmp/$bin-courtesy.log | sed 's/ owner [^ ]*//' | head -40; kill $pid"
