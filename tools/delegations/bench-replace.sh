#!/bin/zsh
# bench-replace.sh BIN CLIENT ACTION — CLIENT reads deleg.txt and holds a delegation; the NAS changes the file by ACTION; CLIENT reads it at once, after 5 s and after 30 s
bin=$1; client=$2; action=$3; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
case $action in
  mv)      cmd="printf 'second version\n' > $B/new.tmp && mv $B/new.tmp $B/deleg.txt" ;;
  rsync)   cmd="printf 'second version\n' > /opt/tmp/src.txt && rsync /opt/tmp/src.txt $B/deleg.txt" ;;
  inplace) cmd="printf 'FIRST VERSION\n' > /opt/tmp/src.txt && touch -r $B/deleg.txt /opt/tmp/src.txt && rsync -a -I --inplace /opt/tmp/src.txt $B/deleg.txt" ;;
  rm)      cmd="rm $B/deleg.txt" ;;
  mvaway)  cmd="mv $B/deleg.txt $B/moved.txt" ;;
  chmod)   cmd="chmod 600 $B/deleg.txt" ;;
  touch)   cmd="touch -d 2000-01-01 $B/deleg.txt" ;;
esac
ssh nas-root "rm -f $B/deleg.txt $B/moved.txt; printf 'first version\n' > $B/deleg.txt; chmod 644 $B/deleg.txt; cd /opt/tmp && nohup ./$bin 20490 $B 1 64 > $bin.log 2>&1 &"
sleep 1.5
look='echo "$(cat /mnt/barge/deleg.txt 2>&1 | tr "\n" " ")| $(stat -c "%a %y" /mnt/barge/deleg.txt 2>/dev/null | cut -c1-23)"'
ssh $client "$S dmesg -C; $S mkdir -p /mnt/barge && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && for i in 1 2 3; do cat /mnt/barge/deleg.txt > /dev/null; done; echo \"before: \$($look)\""
ssh nas-root "python3 -c \"
import time, subprocess; t = time.monotonic()
subprocess.run('''$cmd''', shell=True, check=True)
print(f'the NAS: $action took {(time.monotonic() - t) * 1000:.0f} ms')\"; rm -f /opt/tmp/src.txt"
for t in 0 5 30; do sleep $(( t == 0 ? 0 : (t == 5 ? 5 : 25) )); ssh $client "echo \"t=$t s: \$($look)\""; done
ssh $client "$S umount /mnt/barge; echo \"client: \$($S dmesg | grep -c 'fileid changed') fileid changed\""
sleep 0.5
ssh nas-root "cd /opt/tmp; grep -n 'CB_RECALL\|recalling\|DELEGRETURN\|callback reply\|revoked\|released' $bin.log | sed 's/ owner [^ ]*//'; kill \$(pidof $bin); rm -f $B/moved.txt"
