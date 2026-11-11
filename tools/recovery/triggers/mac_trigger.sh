#!/bin/zsh
# Mac side of #7's no-restart triggers (docs/macos-recovery.md, "Without a restart"). Starts a
# server on a Linux host through server.sh, mounts it with vers=4.1, holds a file open with
# ../macos_held_read.py, causes one trigger, observes, records counts, force-unmounts, and stops
# the server once the Mac sends nothing more.
#
#   mac_trigger.sh barge|nfsd <label> <kind> <block-s> <observe-s>
#
# kind: lapse     drop the Mac's traffic for <block-s>, standing in for sleep
#       conflict  the same; CONFLICT_AT s in, a Linux NFSv4.2 client on the host appends to the file
#       deleg     the same; 3 s in, an append on the host itself breaks the Mac's read delegation
#       reset     kill the Mac's TCP connection once (ss -K); <block-s> is ignored
# After the block ends it observes for <observe-s>.
#
# Environment:
#   SERVER       ssh name of the Linux host, logging in as root (laptop-mbp)
#   SERVER_IP    the host's address as the Mac reaches it (192.168.88.30)
#   MAC_IP       the Mac's address as the host sees it (default: this Mac's address on the route to SERVER_IP)
#   PORT         barge's port (20497); nfsd is always on 2049
#   BIN          barge binary on the host, built for it (barge only), e.g. from
#                zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl
#   PRE          seconds between mount and probe; nfsd needs about 3 to grant the read delegation (0)
#   CONFLICT_AT  seconds into the block before the conflicting append (3)
#   OUT          results directory on the Mac (./e2e-7-out): <label>.out, <label>.probe, mnt-<label>
#
# The host keeps the run in /root/e2e-7/<label>: barge.log or nfsd's tracepoints in trace.txt,
# and trace.pcap. The nfsd backend needs nfs-kernel-server installed and nothing else exported;
# `server.sh nfsd-teardown` on the host undoes its configuration. The Mac mounts as the user,
# without sudo.
set -u
(( $# == 5 )) || { sed -n '2,/^set -u/p' $0 | sed '$d' >&2; exit 2 }
B=$1 L=$2 K=$3 T=$4 O=$5
[[ $B == (barge|nfsd) ]] || { print -u2 "backend: barge or nfsd"; exit 2 }
[[ $K == (lapse|conflict|deleg|reset) ]] || { print -u2 "kind: lapse, conflict, deleg or reset"; exit 2 }
HERE=${0:A:h}
SERVER=${SERVER:-laptop-mbp} SERVER_IP=${SERVER_IP:-192.168.88.30}
MAC_IP=${MAC_IP:-$(ipconfig getifaddr $(route -n get $SERVER_IP | awk '/interface:/ {print $2}'))}
OUT=${OUT:-$PWD/e2e-7-out}; OUT=${OUT:A}
R=(ssh -o BatchMode=yes -o ConnectTimeout=8 $SERVER)
S=/root/e2e-7/server.sh
M=$OUT/mnt-$L LOG=$OUT/$L.out
mkdir -p $M; : > $LOG
log() { print "$(date +%T) $*" | tee -a $LOG }

$R mkdir -p /root/e2e-7 && scp -q $HERE/server.sh $SERVER:$S || exit 1
if [[ $B == barge ]]; then
	P=${PORT:-20497} SRC=$SERVER_IP:/ OPT=,port=${PORT:-20497}
	$R sh $S start barge $L $P ${BIN:?BIN: the barge binary on $SERVER} >> $LOG 2>&1
else
	P=2049 SRC=$SERVER_IP:/srv/e2e-7-nfsd OPT=
	$R sh $S start nfsd $L $MAC_IP >> $LOG 2>&1 || { log "nfsd did not start"; exit 1 }
fi
[[ $K == conflict ]] && $R sh $S writable $L
mount_nfs -o vers=4.1$OPT,timeo=10,retrans=2 $SRC $M >> $LOG 2>&1 || { log "mount failed"; $R sh $S stop $L >> $LOG 2>&1; exit 1 }
log "mounted $SRC"; sleep ${PRE:-0}
python3 $HERE/../macos_held_read.py $M/file --seconds $((15 + T + O)) > $OUT/$L.probe 2>&1 &
PROBE=$!
sleep 12
log "read delegations granted so far: $($R sh $S grants $L)"
if [[ $K == reset ]]; then
	$R "ss -K dst $MAC_IP sport = :$P" >> $LOG 2>&1; log "reset sent"
else
	t0=$SECONDS
	$R sh $S block $MAC_IP $P $T >> $LOG 2>&1; log "blocked for $T s"
	if [[ $K == conflict ]]; then
		sleep ${CONFLICT_AT:-3}; $R sh $S append $L nfs >> $LOG 2>&1; log "linux append done"
	elif [[ $K == deleg ]]; then
		sleep 3; $R sh $S append $L local >> $LOG 2>&1; log "local append done"
	fi
	(( left = T - (SECONDS - t0) )); (( left > 0 )) && sleep $left
fi
log "unblocked (or reset); observing $O s"
sleep $O
log "counts before unmount:"; $R sh $S count $L >> $LOG 2>&1
kill $PROBE 2>/dev/null
diskutil unmount force $M >> $LOG 2>&1; log "force-unmounted"
sleep 3
a=$($R sh $S requests $L); sleep 15; b=$($R sh $S requests $L)
log "client requests 15 s after unmount: $a -> $b"
if [[ $a == $b ]]; then
	$R sh $S stop $L >> $LOG 2>&1; log "server stopped"
else
	log "STILL TRAFFIC after unmount: server left running"
fi
