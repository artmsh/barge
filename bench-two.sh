#!/bin/zsh
# bench-two.sh WORKERS — pc reads big256.bin and laptop-mbp reads big256b.bin at the same time, cold, through $BIN on the NAS
set -e
BIN=${BIN:-barge5}; workers=$1
if [ "$BIN" = v3 ]; then
  ssh nas-root "sync; echo 3 > /proc/sys/vm/drop_caches"
  one() { ssh $1 "$2 mkdir -p /mnt/v3nas && $2 mount -t nfs -o vers=3,rsize=1048576,soft 192.168.88.22:/mnt/HD/HD_a2/Public /mnt/v3nas && s=\$(date +%s.%N); cat /mnt/v3nas/barge-bench/$3 > /dev/null; e=\$(date +%s.%N); $2 umount /mnt/v3nas; python3 -c \"print(f'$1 $3 {\$e-\$s:.2f} s {256/(\$e-\$s):.1f} MB/s')\""; }
  one pc sudo big256.bin & one laptop-mbp "" big256b.bin & wait
  exit 0
fi
pid=$(ssh nas-root "sync; echo 3 > /proc/sys/vm/drop_caches; cd /opt/tmp && nohup ./$BIN 20490 /mnt/HD/HD_a2/Public/barge-bench $workers 64 > $BIN.log 2>&1 & echo \$!; head -1 /proc/stat" | tr '\n' ' ')
read -r pid stat0 <<< "$pid"
sleep 1.5
one() { ssh $1 "$2 mkdir -p /mnt/barge && $2 mount -t nfs -o vers=4.1,port=20490,rsize=1048576,wsize=1048576,soft,timeo=50,retrans=1 192.168.88.22:/ /mnt/barge && s=\$(date +%s.%N); cat /mnt/barge/$3 > /dev/null; e=\$(date +%s.%N); $2 umount /mnt/barge; python3 -c \"print(f'$1 $3 {\$e-\$s:.2f} s {256/(\$e-\$s):.1f} MB/s')\""; }
one pc sudo big256.bin & one laptop-mbp "" big256b.bin & wait
sleep 0.2
tail=$(ssh nas-root "head -1 /proc/stat; awk '{print \$14, \$15}' /proc/$pid/stat; grep -c 'READ \"' /opt/tmp/$BIN.log; grep VmHWM /proc/$pid/status; kill $pid; echo; grep -c CREATE_SESSION /opt/tmp/$BIN.log; grep -c badsession /opt/tmp/$BIN.log" | tr '\n' ' ')
python3 - "$stat0" "$tail" <<'PY'
import sys
a=[int(x) for x in sys.argv[1].split()[1:]]; t=sys.argv[2].split(); b=[int(x) for x in t[1:11]]
ut,st,reads,hwm,cs,bad=int(t[11]),int(t[12]),t[13],t[15],t[17],t[18]
tot=sum(b)-sum(a); busy=lambda v: sum(v)-v[3]-v[4]; bz=busy(b)-busy(a); irq=(b[5]+b[6])-(a[5]+a[6]); iow=b[4]-a[4]
print(f'  barge user {ut/100:.2f} sys {st/100:.2f} s  box busy {100*bz/tot:.0f}% irq {100*irq/tot:.0f}% iowait {100*iow/tot:.0f}%  HWM {hwm} kB  {reads} READs  {cs} CREATE_SESSIONs  {bad} badsession')
PY
