#!/usr/bin/env python3
"""Crash/reclaim and lazy-record checks on a disposable SSH-hosted instance.

Usage: recovery_acceptance.py SSH_HOST ADDRESS REMOTE_BINARY REMOTE_TEST_ROOT PORT
The test root must be new, under /tmp or /opt/tmp. Never uses production state.
"""
import hashlib
import json
import pathlib
import shlex
import socket
import subprocess
import sys
import time
from acceptance import Client, word, hyper


host, address, binary, root, port = sys.argv[1:]
port = int(port)
assert root.startswith(('/tmp/barge-', '/opt/tmp/barge-')) and port > 2049


def remote(code):
    return subprocess.check_output(['ssh', host, 'python3 -c '+shlex.quote(code)], text=True).strip()


remote(f"import os; os.mkdir({root!r}); os.mkdir({root+'/export'!r}); os.mkdir({root+'/state'!r}); open({root+'/export/file'!r},'wb').write(b'recovery data')")
pid = None


def start():
    global pid
    pid = int(remote(f"import subprocess; f=open({root+'/server.log'!r},'ab'); p=subprocess.Popen([{binary!r},{str(port)!r},'../export','4','64','6','1','0','0','1','0'],cwd={root+'/state'!r},stdin=subprocess.DEVNULL,stdout=f,stderr=f,start_new_session=True); print(p.pid)"))
    deadline = time.monotonic()+20
    while True:
        try:
            with socket.create_connection((address,port),timeout=1): break
        except OSError:
            if time.monotonic() >= deadline: raise
            time.sleep(.2)


def stop():
    global pid
    if pid is not None:
        remote(f"import os,signal; assert os.readlink('/proc/{pid}/exe') == {binary!r}; os.kill({pid},signal.SIGKILL)")
        pid = None


def record(owner):
    path = root+'/state/barge.clients/'+hashlib.md5(owner).hexdigest()
    return remote(f"import os; p={path!r}; print(os.stat(p).st_mtime_ns if os.path.exists(p) else 'absent')")


def client(owner, complete=True):
    return Client(address, port, owner).start(complete=complete)


try:
    start()
    a = client(b'recovery-owner-a')
    assert record(a.owner) == 'absent'
    # Anonymous reads and completion are stateless.
    st, _, r = a.send(a.where(b'file')+[word(10)])
    assert st == 0
    assert r.word() == 24 and r.word() == 0 and r.word() == 15 and r.word() == 0
    assert r.word() == 10 and r.word() == 0
    fh = r.opaque()
    assert a.operation(fh,25,b'\0'*16+hyper(0)+word(100))[0] == 0
    assert record(a.owner) == 'absent'
    _, sid, fh = a.open(b'file', create=False)
    stamp = record(a.owner); assert stamp != 'absent'
    assert a.open(b'file', create=False)[0] == 0 and record(a.owner) == stamp
    print('session/completion/anonymous READ: no record; first OPEN durable; repeated OPEN: no rewrite: PASS', flush=True)
    stop(); a.sock.close(); start()
    a = client(b'recovery-owner-a', complete=False)
    rogue = client(b'never-held-state', complete=False)
    assert rogue.open(b'', create=False, claim=1, fh=fh)[0] == 10034
    rogue.close()
    assert a.open(b'', create=False, claim=1, fh=fh)[0] == 0
    assert a.flags & 0x100
    assert a.complete() == 0
    assert a.open(b'', create=False, claim=1, fh=fh)[0] == 10033
    assert a.complete() == 10054
    print('crash after state grant: valid reclaim; completion closes reclaim phase: PASS', flush=True)
    stop(); a.sock.close(); start()
    a = client(b'recovery-owner-a', complete=False)
    assert a.open(b'', create=False, claim=1, fh=fh)[0] == 0
    # Keep renewing the lease but deliberately omit RECLAIM_COMPLETE.
    for _ in range(4):
        assert a.send([word(24)])[0] == 0
        time.sleep(1)
    time.sleep(5)
    assert record(a.owner) == 'absent'
    assert a.call([word(53)+a.session+word(a.sequence+1)+word(0)+word(63)+word(0)])[0] == 10052
    b = client(b'recovery-owner-b')
    assert b.open(b'file', create=False)[0] == 0
    stop(); a.sock.close(); b.sock.close(); start()
    a = client(b'recovery-owner-a', complete=False)
    assert a.open(b'', create=False, claim=1, fh=fh)[0] == 10034
    print('incomplete reclaim/grace expiry removes eligibility across another crash: PASS', flush=True)
finally:
    stop()
