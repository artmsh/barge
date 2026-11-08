#!/usr/bin/env bash
# bench.sh WORKERS SLOTS CLIENT — a cold read of big256.bin through barge-ex45 on the NAS, from a wired Linux CLIENT with sudo
# Prints the process CPU total, then the split per thread from /proc/PID/task/*/stat, sampled after the read and before the unmount
# (the threads of a connection exit with it);
# the server is killed only after the unmount, or umount hangs on a dead server. A client where you are root: SUDO= ./bench.sh 4 64 laptop-mbp
workers=$1 slots=$2 client=$3 sudo=${SUDO-sudo}
bin=barge-ex45
pid=$(ssh nas-root "sync; echo 3 > /proc/sys/vm/drop_caches; cd /opt/tmp && nohup ./$bin 20490 /mnt/HD/HD_a2/Public/barge-bench $workers $slots > $bin.log 2>&1 & echo \$!")
sleep 0.4
ssh $client "$sudo mkdir -p /mnt/barge && $sudo mount -t nfs -o vers=4.1,port=20490,rsize=1048576,wsize=1048576,soft 192.168.88.22:/ /mnt/barge && time cat /mnt/barge/big256.bin > /dev/null"
ssh nas-root "awk '{print \"barge cpu\", (\$14 + \$15) / 100, \"s\"}' /proc/$pid/stat; grep VmHWM /proc/$pid/status; grep -c 'READ \"' /opt/tmp/$bin.log
# per thread: stat is 'tid (comm) state ...'; with the comm cut off, utime and stime are fields 12 and 13, starttime field 20.
# The thread whose tid is the pid is the accept thread; the rest, in tid order, are the pool threads in the order they were
# started: the connection's own, then workers 1..N (check against the READs per worker id in the log, below).
for t in /proc/$pid/task/*; do
  echo \"\${t##*/} \$(sed 's/^.*) //' \$t/stat | awk '{print \$12 / 100, \$13 / 100, \$20}')\"
done | sort -n | awk -v pid=$pid '
  { n++; role = (\$1 == pid) ? \"accept\" : (seen++ ? \"w\" (seen - 1) : \"conn\")
    printf \"  tid %s %-6s user %.2f sys %.2f total %.2f s\\n\", \$1, role, \$2, \$3, \$2 + \$3 }'
echo '  READs per worker id in the log:'
grep 'READ \"' /opt/tmp/$bin.log | sed 's/^\[\([0-9]*\)\].*/\1/' | sort | uniq -c | awk '{printf \"    [%s] %s\\n\", \$2, \$1}'
"
ssh $client "$sudo umount /mnt/barge"
ssh nas-root "kill $pid"
