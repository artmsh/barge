#!/bin/zsh
# tw.sh BIN PORT: a held client connection, the server killed under it, started again at once; then a second server on the same port
bin=$1; port=$2
$bin $port ~/Pictures/test-patterns 1 64 > tw1.log 2>&1 & pid=$!; sleep 0.5
python3 -c "
import socket,time; s=socket.create_connection(('127.0.0.1',$port)); time.sleep(3)" & cl=$!
sleep 0.5; kill $pid; wait $pid 2>/dev/null; sleep 0.2
netstat -an -p tcp | grep "\.$port " | head -3
$bin $port ~/Pictures/test-patterns 1 64 > tw2.log 2>&1 & pid2=$!; sleep 0.5
echo "restart: $(head -c 80 tw2.log)"
$bin $port ~/Pictures/test-patterns 1 64 > tw3.log 2>&1 & pid3=$!; sleep 0.5
echo "second:  $(head -c 80 tw3.log)"
kill $pid2 $pid3 2>/dev/null; wait $cl
