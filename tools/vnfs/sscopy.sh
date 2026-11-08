#!/bin/zsh
# sscopy.sh CLIENT — Server Side Copy on the NAS from CLIENT (laptop-mbp, Linux): a real cp on a vers=4.2 mount
# (which becomes COPY) and on a vers=4.1 mount (which falls back to WRITE), then the custom client's vsscopy vs vcopy.
script_dir=${0:A:h}
client=$1; S=$(ssh $client "command -v sudo >/dev/null && echo sudo || true")
B=/mnt/HD/HD_a2/Public/barge-bench; CP=$B/copy; N=${2:-1000}
ssh nas-root "test -f $CP/f$(printf %04d $((N-1)))" || ssh nas-root "mkdir -p $CP; i=0; while [ \$i -lt $N ]; do printf '%04dxxxxxxxx\n' \$i > $CP/f\$(printf %04d \$i); i=\$((i+1)); done"
ssh nas-root "pidof barge13 && kill \$(pidof barge13); sleep 1; rm -f $CP/*.c $CP/big $CP/big.c; cd /opt/tmp && rm -f barge13-copy.log && nohup ./barge13 20490 $B 1 64 90 1 > barge13-copy.log 2>&1 &"; sleep 1
copies() { ssh nas-root "grep -c '  COPY ' /opt/tmp/barge13-copy.log"; }
writes() { ssh nas-root "grep -c '  WRITE ' /opt/tmp/barge13-copy.log"; }
ssh $client "$S mkdir -p /mnt/barge"
echo "== a real cp of a 128 MiB file on a vers=4.2 mount =="
ssh nas-root "dd if=/dev/urandom of=$CP/big bs=1M count=128 2>/dev/null"
cb=$(copies)
ssh $client "$S mount -t nfs -o vers=4.2,port=20490 192.168.88.22:/ /mnt/barge && t=\$( { /usr/bin/time -p $S cp /mnt/barge/copy/big /mnt/barge/copy/big.c; } 2>&1 | awk '/real/{print \$2}') && $S cmp /mnt/barge/copy/big /mnt/barge/copy/big.c && echo \"  \${t}s, bytes match\"; $S umount /mnt/barge || $S umount -f -l /mnt/barge"
echo "  COPY operations: $(( $(copies) - cb ))"
echo "== the same 128 MiB cp on a vers=4.1 mount (falls back to WRITE) =="
wb=$(writes); ssh nas-root "rm -f $CP/big.c"
ssh $client "$S mount -t nfs -o vers=4.1,port=20490 192.168.88.22:/ /mnt/barge && t=\$( { /usr/bin/time -p $S cp /mnt/barge/copy/big /mnt/barge/copy/big.c; } 2>&1 | awk '/real/{print \$2}') && $S cmp /mnt/barge/copy/big /mnt/barge/copy/big.c && echo \"  \${t}s, bytes match\"; $S umount /mnt/barge || $S umount -f -l /mnt/barge"
echo "  WRITE operations: $(( $(writes) - wb ))"
echo "== $N files of ~14 B: vsscopy (server-side) vs vcopy (through the client) =="
ssh nas-root "rm -f $CP/*.c"
for D in 1 4 16; do ssh $client "python3 - sscopy 192.168.88.22 copy $N $D" < "$script_dir/vread.py"; ssh nas-root "rm -f $CP/*.c"; done
for D in 1 4 16; do ssh $client "python3 - vcopy 192.168.88.22 copy $N $D" < "$script_dir/vread.py"; ssh nas-root "rm -f $CP/*.c"; done
ssh nas-root "kill \$(pidof barge13); rm -f $CP/*.c $CP/big"
scp -q nas-root:/opt/tmp/barge13-copy.log .
