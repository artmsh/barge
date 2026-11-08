#!/bin/zsh
# bench-pause.sh LEASE PAUSE — barge7 on the NAS with a LEASE-second lease; pc reads half of big256.bin over a hard mount, is silent for PAUSE seconds, reads the rest
script_dir=${0:A:h}
set -e
lease=$1; pause=$2
scp -q "$script_dir/pause-reader.py" pc:/tmp/pause-reader.py
pid=$(ssh nas-root "sync; echo 3 > /proc/sys/vm/drop_caches; cd /opt/tmp && nohup ./barge7 20490 /mnt/HD/HD_a2/Public/barge-bench 1 64 $lease > barge7.log 2>&1 & echo \$!")
sleep 1.5
ssh pc "sudo mkdir -p /mnt/barge && sudo mount -t nfs -o vers=4.1,port=20490,rsize=1048576,wsize=1048576 192.168.88.22:/ /mnt/barge && python3 /tmp/pause-reader.py /mnt/barge/big256.bin $pause; sudo umount /mnt/barge"
sleep 0.5
ssh nas-root "cd /opt/tmp; grep -n 'expired\|badsession\|stale_clientid\|EXCHANGE_ID verifier\|CREATE_SESSION clientid\|DESTROY\|OPEN \|RECLAIM\|bad_stateid\|no_grace' barge7.log | grep -v 'asked\|granted'; echo; grep -c 'READ \"' barge7.log; kill $pid; md5sum /mnt/HD/HD_a2/Public/barge-bench/big256.bin"
