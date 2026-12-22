#!/bin/sh
# Server side of #7's no-restart triggers (docs/macos-recovery.md, "Without a restart"), run as
# root on a Linux host. mac_trigger.sh copies it to /root/e2e-7 and drives it over ssh. Both
# backends serve the same probe file with a 10 s lease, read delegations, and every client
# squashed to 501:1000; each run keeps a pcap and the server's own record in /root/e2e-7/<label>.
#
#   server.sh start barge <label> <port> <barge-binary>
#       a fresh export and state directory and a disposable barge on <port>; its per-operation
#       log is barge.log
#   server.sh start nfsd <label> <mac-ip>
#       kernel nfsd on 2049 (nfs-kernel-server installed, nothing else exported), configured
#       below and restarted, and the grace period waited out; nfsd tracepoints go to trace.txt
#   server.sh writable <label>          make the probe file writable by the squashed user
#   server.sh grants <label>            read delegations granted so far
#   server.sh block <mac-ip> <port> <seconds>
#       drop the Mac's traffic to <port> both ways; the removal is armed here
#   server.sh append <label> nfs|local
#       append a line to the probe file through a local NFSv4.2 mount (a conflicting client)
#       or directly on the host (a local conflict); either waits up to 60 s for a recall
#   server.sh count <label>             counts from barge.log or trace.txt
#   server.sh requests <label>          client requests so far, to see whether traffic stopped
#   server.sh stop <label>              stop the capture, and barge; nfsd keeps running
#   server.sh nfsd-teardown             stop nfsd and remove what `start nfsd` configured
set -u
W=/root/e2e-7 X=/srv/e2e-7-nfsd T=/sys/kernel/tracing/instances/e2e7

probe_file() {
	printf 'held-read probe file: the first 64 bytes never change during a run.\n%s\n' \
		"$(head -c 300 /dev/zero | tr '\0' x)" > "$1/file"
	chmod 644 "$1/file"
}
backend() { cat $W/$1/backend; }
file_of() { if [ "$(backend $1)" = barge ]; then echo $W/$1/x/file; else echo $X/file; fi; }

case $1 in
start)
	B=$2 D=$W/$3
	rm -rf $D && mkdir -p $D && echo $B > $D/backend
	case $B in
	barge)
		P=$4 BIN=$5
		echo $P > $D/port
		mkdir -p $D/state $D/x && chmod 755 $D/x && probe_file $D/x
		# PORT DIR WORKERS SLOTS LEASE WRITABLE BUFFERS SQUASH LOG DELEGATIONS
		(cd $D/state && exec $BIN $P $D/x 4 64 10 1 0 501:1000 1 1 > $D/barge.log 2>&1 < /dev/null) &
		echo $! > $D/pid
		setsid tcpdump -i any -s 0 -w $D/trace.pcap tcp port $P > $D/tcpdump.log 2>&1 < /dev/null &
		echo $! > $D/tcpdump.pid
		sleep 1; head -3 $D/barge.log ;;
	nfsd)
		M=$4
		echo 2049 > $D/port
		mkdir -p /etc/nfs.conf.d /etc/exports.d $X && chmod 755 $X && probe_file $X
		printf '# barge #7 comparison: 10 s lease and grace, as in the barge runs\n[nfsd]\nlease-time=10\ngrace-time=10\nvers3=n\n' \
			> /etc/nfs.conf.d/e2e7.conf
		o=rw,all_squash,anonuid=501,anongid=1000,no_subtree_check,insecure
		echo "$X $M($o) 127.0.0.1($o)" > /etc/exports.d/e2e7.exports
		systemctl restart nfs-server || exit 1
		[ -d $T ] || mkdir $T
		echo 0 > $T/tracing_on; echo > $T/trace; echo 16384 > $T/buffer_size_kb
		for e in nfsd_compound_status nfsd_seq4_status nfsd_cb_recall nfsd_cb_recall_done nfsd_cb_lost nfsd_stid_revoke \
		         nfsd_deleg_read nfsd_deleg_return nfsd_clid_fresh nfsd_clid_confirmed nfsd_clid_reclaim_complete \
		         nfsd_clid_purged nfsd_clid_destroyed nfsd_mark_client_expired nfsd_clid_stale nfsd_grace_start nfsd_end_grace; do
			echo 1 > $T/events/nfsd/$e/enable 2>/dev/null || echo "no tracepoint $e"
		done
		echo 1 > $T/tracing_on
		setsid sh -c "exec cat $T/trace_pipe" > $D/trace.txt 2>/dev/null < /dev/null &
		echo $! > $D/cat.pid
		setsid tcpdump -i any -s 0 -w $D/trace.pcap tcp port 2049 > $D/tcpdump.log 2>&1 < /dev/null &
		echo $! > $D/tcpdump.pid
		sleep 14; echo "nfsd restarted, grace over: lease $(cat /proc/fs/nfsd/nfsv4leasetime) s" ;;
	*) echo "backend: barge or nfsd" >&2; exit 2 ;;
	esac ;;
writable)
	chmod 666 "$(file_of $2)" ;;
grants)
	if [ "$(backend $2)" = barge ]; then grep -c 'read delegation' $W/$2/barge.log; else grep -c nfsd_deleg_read $W/$2/trace.txt; fi ;;
block)
	M=$2 P=$3 S=$4
	nft add table inet barge7
	nft add chain inet barge7 in '{ type filter hook input priority -10; }'
	nft add chain inet barge7 out '{ type filter hook output priority -10; }'
	nft add rule inet barge7 in ip saddr $M tcp dport $P drop
	nft add rule inet barge7 out ip daddr $M tcp sport $P drop
	nohup setsid sh -c "sleep $S; nft delete table inet barge7" > /dev/null 2>&1 < /dev/null &
	echo "blocked $M:$P for $S s" ;;
append)
	D=$W/$2 F=$(file_of $2)
	case $3 in
	local)
		timeout 60 sh -c "echo local >> $F"; echo append-rc=$? ;;
	nfs)
		if [ "$(backend $2)" = barge ]; then src=127.0.0.1:/ opt=,port=$(cat $D/port); else src=127.0.0.1:$X opt=; fi
		mkdir -p $D/lnx && mount -t nfs -o vers=4.2$opt,soft,timeo=50,retrans=2 $src $D/lnx || exit 1
		timeout 60 sh -c "echo linux >> $D/lnx/file"; echo append-rc=$?
		umount -f -l $D/lnx ;;
	esac ;;
count)
	D=$W/$2
	if [ "$(backend $2)" = barge ]; then
		for k in EXCHANGE_ID CREATE_SESSION RECLAIM_COMPLETE complete_already no_grace bad_stateid badsession stale_clientid \
		         'READ "' 'read delegation' recalling revoked 'courtesy clientid' 'expired after' released; do
			printf '%-20s %s\n' "$k" "$(grep -c -- "$k" $D/barge.log)"
		done
	else
		echo "op status count (0 ok, 10022 STALE_CLIENTID, 10025 BAD_STATEID, 10033 NO_GRACE, 10052 BADSESSION, 10054 COMPLETE_ALREADY, 10063 SEQ_MISORDERED, 10087 DELEG_REVOKED)"
		grep -o 'nfsd_compound_status:.*' $D/trace.txt | sed -E 's/.*op=[0-9]+\/[0-9]+ ([A-Z_]+) status=(-?[0-9]+).*/\1 \2/' |
			sort | uniq -c | sort -rn | head -30
		echo "-- SEQUENCE status flags:"
		grep -o 'nfsd_seq4_status:.*' $D/trace.txt | grep -o 'status_flags=[^ ]*' | sort | uniq -c
		for e in nfsd_deleg_read nfsd_cb_recall: nfsd_cb_lost nfsd_stid_revoke nfsd_deleg_return nfsd_clid_fresh nfsd_clid_confirmed \
		         nfsd_clid_reclaim_complete nfsd_mark_client_expired nfsd_clid_purged nfsd_clid_destroyed nfsd_clid_stale; do
			printf '%-28s %s\n' $e "$(grep -c "$e" $D/trace.txt)"
		done
	fi ;;
requests)
	# barge also logs lease events of its own, so count only what a client sent
	if [ "$(backend $2)" = barge ]; then grep -c -E '^\[[0-9]+\] (COMPOUND|NULL)' $W/$2/barge.log
	else grep -c nfsd_compound_status $W/$2/trace.txt; fi ;;
stop)
	D=$W/$2
	if [ "$(backend $2)" = barge ]; then
		kill "$(cat $D/pid)" "$(cat $D/tcpdump.pid)" 2>/dev/null
	else
		kill "$(cat $D/cat.pid)" "$(cat $D/tcpdump.pid)" 2>/dev/null
		echo 0 > $T/tracing_on; echo 0 > $T/events/enable
	fi
	sleep 1; echo stopped ;;
nfsd-teardown)
	systemctl stop nfs-server
	rm -f /etc/nfs.conf.d/e2e7.conf /etc/exports.d/e2e7.exports
	rmdir /etc/nfs.conf.d /etc/exports.d 2>/dev/null
	rm -rf $X
	[ -d $T ] && rmdir $T
	echo "nfsd stopped, its #7 configuration removed" ;;
*)
	sed -n '2,/^set -u/p' "$0" | sed '$d' >&2; exit 2 ;;
esac
