#!/bin/zsh
# run.sh CLIENT WORKERS FILE[,FILE] — cold read of the files (concurrently if two) through barge-ex55 from one client. Caller holds /opt/tmp/.barge-bench-lock.
BIN=barge-ex55
client=$1 workers=$2 files=(${(s:,:)3})
S=$(ssh $client '[ "$(id -u)" = 0 ] || echo sudo')
MP=/mnt/barge-ex55
pid=$(ssh nas "sync; echo 3 > /proc/sys/vm/drop_caches; cd /opt/tmp && nohup ./$BIN 20490 /mnt/HD/HD_a2/Public/barge-bench $workers 64 > $BIN.log 2>&1 & echo \$!; head -1 /proc/stat" | tr '\n' ' ')
read -r pid stat0 <<< "$pid"
sleep 0.4
cmd="$S mkdir -p $MP && $S mount -t nfs -o vers=4.1,port=20490,rsize=1048576,wsize=1048576,soft,timeo=50,retrans=1 192.168.88.22:/ $MP && s=\$(date +%s.%N);"
for f in $files; do cmd+=" ( cat $MP/$f > /dev/null; echo \"$f \$(date +%s.%N)\" ) &"; done
cmd+=" wait; echo S \$s; $S umount $MP"
out=$(ssh $client "$cmd")
sleep 0.2
tail=$(ssh nas "head -1 /proc/stat; awk '{print \$14, \$15}' /proc/$pid/stat; grep -c 'READ \"' /opt/tmp/$BIN.log; grep VmHWM /proc/$pid/status; kill $pid" | tr '\n' ' ')
python3 - "$client" "$workers" "${(j:,:)files}" "$stat0" "$tail" "$out" <<'PY'
import sys
c,w,fs,stat0,tail,out=sys.argv[1:]
t=tail.split(); stat1=' '.join(t[:11]); ut,st,reads,hwm=t[11],t[12],t[13],t[15]
a=[int(x) for x in stat0.split()[1:]]; b=[int(x) for x in stat1.split()[1:]]
o=out.split(); d=dict(zip(o[0::2],o[1::2])); s=float(d.pop('S'))
walls={f:float(e)-s for f,e in d.items()}; wall=max(walls.values()); n=len(walls)
busy=lambda v: sum(v)-v[3]-v[4]; tot=sum(b)-sum(a)
per=' '.join(f'{f}:{x:5.2f}s/{256/x:5.1f}' for f,x in walls.items())
print(f'{c} workers {w} files {n}  wall {wall:5.2f} s  sum {256*n/wall:6.1f} MB/s  [{per}]  barge user {int(ut)/100:.2f} sys {int(st)/100:.2f}  box busy {100*(busy(b)-busy(a))/tot:3.0f}% iowait {100*(b[4]-a[4])/tot:2.0f}%  HWM {hwm} kB  {reads} READs')
PY
