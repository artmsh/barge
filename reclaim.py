#!/usr/bin/env python3
"""A restart under two clients: reclaims, RECLAIM_COMPLETE, share reservations, and the grace period barge.deny asks for."""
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
RECLAIM_COMPLETE, LOOKUP, CLOSE = 58, 15, 4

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

if sys.argv[1] == 'hold':  # reclaim.py hold HOST NAME: open NAME on that barge denying reads, as soon as it may; keep it open
    host, port, name = sys.argv[2], 20490, sys.argv[3].encode()
    a = Client(b'deny holder'); a.start(); t0 = time.time()
    while (st := a.open(deny=1)) == 10013: time.sleep(2)
    print(f'OPEN denying reads -> {st} after {time.time() - t0:.0f} s', flush=True)
    while True: time.sleep(5); a.send([word(PUTROOTFH)])
barge, export, name = sys.argv[1], sys.argv[2], sys.argv[3].encode()
host, port, lease = '127.0.0.1', 20490, 3
def boot():
    proc = subprocess.Popen([barge, str(port), export, '4', '64', str(lease)], stdout=log, stderr=log)
    for _ in range(50):  # until it listens, or says why it can't
        if proc.poll() is not None: sys.exit(f'barge exited: {open("reclaim.log").read().splitlines()[-1]}')
        try: socket.create_connection((host, port)).close(); return proc
        except ConnectionRefusedError: time.sleep(0.1)
    sys.exit('barge is not listening after 5 s')
log = open('reclaim.log', 'w'); server = boot()
a, b = Client(b'reclaim A'), Client(b'reclaim B')
print('A RECLAIM_COMPLETE                        ->', a.start())
print('A OPEN, denying reads                     ->', a.open(deny=1))
time.sleep(lease); print(f'{lease} s later, the first grace period over:')
print('A OPEN, denying reads                     ->', a.open(deny=1))
b.start()
print('B OPEN                                    ->', b.open())
print('A RECLAIM_COMPLETE again                  ->', a.complete())
print('A OPEN with CLAIM_PREVIOUS                ->', a.open(deny=1, claim=1))
print('barge.deny:', open('barge.deny').read().strip())
server.kill(); server.wait(); server = boot(); print('barge killed and started again')
a, b = Client(b'reclaim A'), Client(b'reclaim B')
a.start(complete=False); b.start(complete=False)
print('B OPEN with CLAIM_PREVIOUS                ->', b.open(claim=1))
print('A OPEN with CLAIM_PREVIOUS, denying reads ->', a.open(deny=1, claim=1))
print('B CLOSE, then RECLAIM_COMPLETE            ->', b.close(), b.complete())
print('B OPEN                                    ->', b.open())
print('A OPEN before its RECLAIM_COMPLETE        ->', a.open())
print('A OPEN with CLAIM_PREVIOUS, denying reads ->', a.open(deny=1, claim=1))
print('A RECLAIM_COMPLETE                        ->', a.complete())
print('A OPEN with CLAIM_PREVIOUS again          ->', a.open(deny=1, claim=1))
time.sleep(lease + 0.5); print(f'{lease} s later, the grace period over:')
print('B OPEN                                    ->', b.open())
print('A CLOSE                                   ->', a.close())
print('B OPEN                                    ->', b.open())
time.sleep(lease / 3 + 1)
print('barge.deny there:', os.path.exists('barge.deny'))
server.kill(); server.wait()
