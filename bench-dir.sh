#!/bin/zsh
# bench-dir.sh BIN CLIENT — CLIENT holds a delegation on ex91/a/b/f.txt; the NAS renames the folder a to a2; CLIENT reads the file at once, after 5 s and after 30 s
bin=$1; client=$2; LEASE=${3:-90}; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas "rm -rf $B/ex91; mkdir -p $B/ex91/a/b; printf 'first version\n' > $B/ex91/a/b/f.txt; chmod 644 $B/ex91/a/b/f.txt; cd /opt/tmp && nohup ./$bin 20490 $B 1 64 $LEASE > $bin.log 2>&1 &"
sleep 1.5
look='echo "$(cat /mnt/barge/ex91/a/b/f.txt 2>&1 | tr "\n" " ")"'
ssh $client "$S dmesg -C; $S mkdir -p /mnt/barge && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && for i in 1 2 3; do cat /mnt/barge/ex91/a/b/f.txt > /dev/null; done; echo \"before: \$($look)\""
ssh nas "python3 -c \"
import time, subprocess; t = time.monotonic()
subprocess.run('mv $B/ex91/a $B/ex91/a2', shell=True, check=True)
print(f'the NAS: mv took {(time.monotonic() - t) * 1000:.0f} ms')
while time.monotonic() - t < 40:
    log = open('/opt/tmp/$bin.log').read()
    if 'released' in log.split('ex91/a/b/f.txt\\\" no longer')[-1] and 'no longer' in log: break
    time.sleep(0.02)
print(f'first event to release in the log: {(time.monotonic() - t) * 1000:.0f} ms after the mv')\""
for t in 0 5 30; do sleep $(( t == 0 ? 0 : (t == 5 ? 5 : 25) )); ssh $client "echo \"t=$t s: \$($look)\"; ls /mnt/barge/ex91 | tr '\n' ' '"; done
ssh $client "$S umount /mnt/barge; $S dmesg | tail -5"
sleep 0.5
ssh nas "cd /opt/tmp; grep -n 'CB_RECALL\|recalling\|DELEGRETURN\|callback reply\|revoked\|released\|stale\|DESTROY_CLIENTID\|changed' $bin.log | sed 's/ owner [^ ]*//'; kill \$(pidof $bin); rm -rf $B/ex91"
