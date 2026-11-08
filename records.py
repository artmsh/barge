#!/usr/bin/env python3
"""Client records across restarts: who may reclaim, RECLAIM_BAD for the rest, and a grace period that ends when the recorded clients have finished."""
import socket, struct, sys, os, time, subprocess, shutil, signal
import socket, struct, sys, os, time, subprocess

def word(v): return struct.pack('>I', v)
def hyper(v): return struct.pack('>Q', v)
def opaque(b): return word(len(b)) + b + b'\0' * (-len(b) % 4)

xid = 0x52000000
def call(args, proc=1):
    global xid
    xid += 1
    body = word(xid) + word(0) + word(2) + word(100003) + word(4) + word(proc) + word(0) + opaque(b'') + word(0) + opaque(b'')
    return body + args

def compound(ops, tag=b'reclaim'):
    return call(opaque(tag) + word(1) + word(len(ops)) + b''.join(ops))

def rpc(sock, msg):
    sock.sendall(word(0x80000000 | len(msg)) + msg)
    mark = struct.unpack('>I', recvn(sock, 4))[0]
    assert mark & 0x80000000
    return recvn(sock, mark & 0x7fffffff)

def recvn(sock, n):
    buf = b''
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk: raise EOFError
        buf += chunk
    return buf

class R:
    def __init__(self, b): self.b, self.p = b, 0
    def word(self):
        v = struct.unpack_from('>I', self.b, self.p)[0]; self.p += 4; return v
    def hyper(self):
        v = struct.unpack_from('>Q', self.b, self.p)[0]; self.p += 8; return v
    def fixed(self, n):
        v = self.b[self.p:self.p+n]; self.p += n; return v
    def opaque(self):
        n = self.word(); return self.fixed(n + (-n % 4))[:n]

def reply_body(raw):
    r = R(raw)
    r.word(); assert r.word() == 1  # reply
    assert r.word() == 0  # accepted
    r.word(); r.opaque()  # verifier
    assert r.word() == 0  # success
    return raw[r.p:]

SEQUENCE, PUTROOTFH, GETFH, OPEN, READ, CREATE_SESSION, EXCHANGE_ID = 53, 24, 10, 18, 25, 43, 42
RECLAIM_COMPLETE, LOOKUP, CLOSE, DESTROY_SESSION, DESTROY_CLIENTID = 58, 15, 4, 44, 57

def results(body):
    """status, {op: status}, and the decoded OPEN stateid / GETFH handle / READ data if present"""
    r = R(body); out = {}
    status = r.word(); r.opaque(); n = r.word()
    for _ in range(n):
        op = r.word(); st = r.word(); out[op] = st
        if st != 0: break
        if op == SEQUENCE: r.fixed(16); r.word(); r.word(); r.word(); r.word(); r.word()
        elif op == PUTROOTFH: pass
        elif op == GETFH: out['fh'] = r.opaque()
        elif op == OPEN:
            out['stateid'] = r.fixed(16); r.word(); r.hyper(); r.hyper(); r.word()
            for _ in range(r.word()): r.word()
            r.word()
        elif op == READ: r.word(); out['data'] = r.opaque()
        elif op == LOOKUP: pass
        else: break
    return status, out

def seq(sid, seqid, slot): return word(SEQUENCE) + sid + word(seqid) + word(slot) + word(15) + word(0)
chan = word(0) + word(1 << 20) + word(1 << 20) + word(4096) + word(16) + word(16) + word(0)

class Client:
    def __init__(self, name):
        self.sock = socket.create_connection((host, port)); self.name = name; self.verifier = name[-8:].rjust(8)
    def start(self, complete=True):
        body = reply_body(rpc(self.sock, compound([word(EXCHANGE_ID) + self.verifier + opaque(self.name) + word(0) + word(0) + word(0)])))
        r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == EXCHANGE_ID and r.word() == 0
        clientid, create_seq = r.hyper(), r.word()
        self.clientid = clientid
        body = reply_body(rpc(self.sock, compound([word(CREATE_SESSION) + hyper(clientid) + word(create_seq) + word(0) + chan + chan + word(0x40000000) + word(1) + word(0) + opaque(b'')])))
        r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == CREATE_SESSION and r.word() == 0
        self.sid, self.seqid = r.fixed(16), 0
        if complete: return self.complete()
    def send(self, ops):
        self.seqid += 1
        return results(reply_body(rpc(self.sock, compound([seq(self.sid, self.seqid, 0)] + ops))))
    def complete(self):
        r = R(reply_body(rpc(self.sock, compound([seq(self.sid, self.seqid + 1, 0), word(RECLAIM_COMPLETE) + word(0)]))))
        self.seqid += 1; r.word(); r.opaque(); r.word(); r.word(); r.word(); r.fixed(16 + 20)
        assert r.word() == RECLAIM_COMPLETE; return r.word()
    def open(self, deny=0, claim=0):
        how = word(OPEN) + word(0) + word(1) + word(deny) + hyper(0) + opaque(self.name) + word(0) + word(claim)
        how += opaque(name) if claim == 0 else word(0)  # CLAIM_NULL names the file; CLAIM_PREVIOUS: no delegation was held
        where = [word(PUTROOTFH)] + ([word(LOOKUP) + opaque(name)] if claim == 1 else [])
        st, out = self.send(where + [how])
        if st == 0: self.stateid = out['stateid']
        return st
    def close(self):
        return self.send([word(PUTROOTFH), word(LOOKUP) + opaque(name), word(CLOSE) + word(0) + self.stateid])[1].get(CLOSE)

if sys.argv[1] == 'hold':  # records.py hold HOST NAME [SLOW]: open NAME denying reads and keep it; when barge goes away, come back, reclaim it, and finish SLOW s later
    host, port, name, slow = sys.argv[2], 20490, sys.argv[3].encode(), float(sys.argv[4]) if len(sys.argv) > 4 else 0
    first = True
    def goodbye(*_):  # killed: close the open and destroy the session and the client id, so that the record goes too
        try:
            a.close(); rpc(a.sock, compound([word(DESTROY_SESSION) + a.sid])); rpc(a.sock, compound([word(DESTROY_CLIENTID) + hyper(a.clientid)]))
            print('goodbye: CLOSE, DESTROY_SESSION, DESTROY_CLIENTID', flush=True)
        except (OSError, EOFError): print('goodbye: barge is gone', flush=True)
        sys.exit(0)
    signal.signal(signal.SIGTERM, goodbye)
    while True:
        try:
            a = Client(b'deny holder'); t0 = time.time()
            if first:
                a.start()
                while (st := a.open(deny=1)) == 10013: time.sleep(2)
                print(f'OPEN denying reads -> {st} after {time.time() - t0:.0f} s', flush=True)
            else:
                a.start(complete=False); st = a.open(deny=1, claim=1)
                for _ in range(int(slow / 2)): time.sleep(2); a.send([word(PUTROOTFH)])
                rc = a.complete()
                print(f'barge is back: OPEN with CLAIM_PREVIOUS, denying reads -> {st}, RECLAIM_COMPLETE {time.time() - t0:.0f} s later -> {rc}', flush=True)
            first = False
            while True: time.sleep(5); a.send([word(PUTROOTFH)])
        except (OSError, EOFError):
            time.sleep(0.5)
barge, export, name = sys.argv[1], sys.argv[2], sys.argv[3].encode()
host, port, lease = '127.0.0.1', 20490, 3
def boot():
    proc = subprocess.Popen([barge, str(port), export, '4', '64', str(lease)], stdout=log, stderr=log)
    for _ in range(50):  # until it listens, or says why it can't
        if proc.poll() is not None: sys.exit(f'barge exited: {open("records.log").read().splitlines()[-1]}')
        try: socket.create_connection((host, port)).close(); return proc
        except ConnectionRefusedError: time.sleep(0.1)
    sys.exit('barge is not listening after 5 s')
def restart():
    global server
    server.kill(); server.wait(); server = boot()
    print(f'barge killed and started again with {records()} record(s)')
def records(): return len(os.listdir('barge.clients'))
shutil.rmtree('barge.clients', ignore_errors=True)
if os.path.exists('barge.deny'): os.remove('barge.deny')
log = open('records.log', 'w'); server = boot()
a, b = Client(b'records A'), Client(b'records B')
print('records at the first start                ->', records())
print('A RECLAIM_COMPLETE                        ->', a.start())
print('records, and what the one holds           ->', records(), open('barge.clients/' + os.listdir('barge.clients')[0], 'rb').read())
print('A OPEN, denying reads, with no grace period ->', a.open(deny=1))
b.start(); print('B OPEN                                    ->', b.open())
restart()
a, b, c = Client(b'records A'), Client(b'records B'), Client(b'records C')
a.start(complete=False); b.start(complete=False); c.start(complete=False)
print('C OPEN with CLAIM_PREVIOUS, never recorded ->', c.open(claim=1))
print('C RECLAIM_COMPLETE                        ->', c.complete())
print('B OPEN with CLAIM_PREVIOUS, recorded, nothing held ->', b.open(claim=1))
print('B CLOSE, then RECLAIM_COMPLETE            ->', b.close(), b.complete())
print('C OPEN in the grace period                ->', c.open())
print('A OPEN with CLAIM_PREVIOUS, denying reads ->', a.open(deny=1, claim=1))
t0 = time.time(); print('A RECLAIM_COMPLETE, the last one owed     ->', a.complete())
print(f'C OPEN {time.time() - t0:.1f} s later, the grace period over early ->', c.open())
restart()
a, b = Client(b'records A'), Client(b'records B')
a.start(complete=False); b.start(complete=False)
print('A OPEN with CLAIM_PREVIOUS, denying reads ->', a.open(deny=1, claim=1))
print('B RECLAIM_COMPLETE; A and C say nothing   ->', b.complete())
def wait(client):  # a lease and a half, with one client renewing every second
    t0 = time.time()
    while time.time() - t0 < lease + 1.5: time.sleep(1); client.send([word(PUTROOTFH)])
wait(b); print(f'{lease} s later, the grace period over by the clock: records ->', records())
restart()
a, b = Client(b'records A'), Client(b'records B')
a.start(complete=False); b.start(complete=False)
print('A OPEN with CLAIM_PREVIOUS, its record purged ->', a.open(claim=1))
print('A RECLAIM_COMPLETE                        ->', a.complete())
print('B RECLAIM_COMPLETE, the one owed          ->', b.complete())
wait(b); print(f"{lease} s later, A's lease expired: records ->", records(), ' barge.deny there:', os.path.exists('barge.deny'))
restart()
a = Client(b'records A'); a.start(complete=False)
print('A OPEN with CLAIM_PREVIOUS, its lease having expired ->', a.open(claim=1))
server.kill(); server.wait()
