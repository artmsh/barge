#!/bin/zsh
# folder.sh BIN CLIENT — CLIENT reads photos/deleg.txt and holds a delegation; the NAS renames the folder; CLIENT reads both names at once, after 5 s and after 30 s, then unmounts
bin=$1; client=$2; S=$(ssh $client "command -v sudo > /dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench
ssh nas-root "rm -rf $B/photos $B/photos-2025; mkdir $B/photos; printf 'first version\n' > $B/photos/deleg.txt; cd /opt/tmp && nohup ./$bin 20490 $B 1 64 > $bin-folder.log 2>&1 &"
sleep 1.5
look='echo "old: $(cat /mnt/barge/photos/deleg.txt 2>&1 | tr "\n" " ")| new: $(cat /mnt/barge/photos-2025/deleg.txt 2>&1 | tr "\n" " ")"'
ssh $client "$S dmesg -C; $S mkdir -p /mnt/barge && $S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && for i in 1 2 3; do cat /mnt/barge/photos/deleg.txt > /dev/null; done"
ssh nas-root "mv $B/photos $B/photos-2025"
for t in 0 5 30; do sleep $(( t == 0 ? 0 : (t == 5 ? 5 : 25) )); ssh $client "echo \"t=$t s: \$($look)\""; done
ssh $client "s=\$(date +%s.%N); $S umount /mnt/barge; e=\$(date +%s.%N); echo \"umount: \$(awk \"BEGIN{print \$e - \$s}\") s\"; echo \"client: \$($S dmesg | grep -c 'fileid changed') fileid changed\""
sleep 0.5
ssh nas-root "cd /opt/tmp; grep -n 'read delegation\|CB_RECALL\|recalling\|DELEGRETURN\|callback reply\|revoked\|released\|clientid_busy\|-> stale' $bin-folder.log | sed 's/ for clientid [^ ]*//' | head -20; kill \$(pidof $bin); rm -rf $B/photos $B/photos-2025"
