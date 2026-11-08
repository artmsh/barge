#!/bin/zsh
# hardlink.sh BIN CLIENT — two names for one inode, a delegation on each; chmod on the NAS recalls both; then a rename over one name
bin=$1; client=$2; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas-root "rm -f $B/deleg.txt $B/alias.txt; printf 'first version\n' > $B/deleg.txt; chmod 644 $B/deleg.txt; ln $B/deleg.txt $B/alias.txt; cd /opt/tmp && nohup ./$bin 20490 $B 1 64 > $bin-hl.log 2>&1 &"
sleep 1.5
ssh $client "$S mkdir -p /mnt/barge && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && for i in 1 2 3; do cat /mnt/barge/deleg.txt /mnt/barge/alias.txt > /dev/null; done"
ssh nas-root "chmod 600 $B/deleg.txt"; sleep 1
ssh $client "for i in 1 2 3; do cat /mnt/barge/deleg.txt /mnt/barge/alias.txt > /dev/null; done; stat -c '%n %a %i' /mnt/barge/deleg.txt /mnt/barge/alias.txt"
ssh nas-root "printf 'second version\n' > $B/new.tmp && mv $B/new.tmp $B/deleg.txt"; sleep 1
ssh $client "cat /mnt/barge/deleg.txt /mnt/barge/alias.txt; $S umount /mnt/barge"
sleep 0.5
ssh nas-root "cd /opt/tmp; grep -n 'read delegation\|recalling\|DELEGRETURN\|released\|no inotify' $bin-hl.log | sed 's/ for clientid [^ ]*//'; kill \$(pidof $bin); rm -f $B/alias.txt"
