#!/usr/bin/env bash
# bench.sh WORKERS SLOTS CLIENT — a cold read of big256.bin through barge5 on the NAS, from a wired Linux CLIENT with sudo
workers=$1 slots=$2 client=$3
pid=$(ssh nas "sync; echo 3 > /proc/sys/vm/drop_caches; cd /opt/tmp && nohup ./barge5 20490 /mnt/HD/HD_a2/Public/barge-bench $workers $slots > barge5.log 2>&1 & echo \$!")
sleep 0.4
ssh $client "sudo mkdir -p /mnt/barge && sudo mount -t nfs -o vers=4.1,port=20490,rsize=1048576,wsize=1048576,soft 192.168.88.22:/ /mnt/barge && time cat /mnt/barge/big256.bin > /dev/null; sudo umount /mnt/barge"
ssh nas "awk '{print \"barge cpu\", (\$14 + \$15) / 100, \"s\"}' /proc/$pid/stat; grep VmHWM /proc/$pid/status; grep -c 'READ \"' /opt/tmp/barge5.log; kill $pid"
