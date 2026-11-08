#!/usr/bin/env python3
"""Leases and ownership: a stateid is its client's, a silent client loses everything, a full table expires the silent."""
import socket, struct, sys, os, time

def word(v): return struct.pack('>I', v)
def hyper(v): return struct.pack('>Q', v)
def opaque(b): return word(len(b)) + b + b'\0' * (-len(b) % 4)

xid = 0x4b000000
def call(args, proc=1):
    global xid
    xid += 1
    body = word(xid) + word(0) + word(2) + word(100003) + word(4) + word(proc) + word(0) + opaque(b'') + word(0) + opaque(b'')
    return body + args

def compound(ops, tag=b'lease'):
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
RECLAIM_COMPLETE = 58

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
        else: break
    return status, out

def seq(sid, seqid, slot): return word(SEQUENCE) + sid + word(seqid) + word(slot) + word(15) + word(0)
chan = word(0) + word(1 << 20) + word(1 << 20) + word(4096) + word(16) + word(16) + word(0)

class Client:
    def __init__(self, name, verifier=None):
        self.sock = socket.create_connection((host, port)); self.name = name
        self.verifier = verifier or os.urandom(8); self.seqid = 0
    def exchange(self):
        body = reply_body(rpc(self.sock, compound([word(EXCHANGE_ID) + self.verifier + opaque(self.name) + word(0) + word(0) + word(0)])))
        r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == EXCHANGE_ID
        st = r.word()
        if st: return st
        self.clientid, self.create_seq = r.hyper(), r.word(); return 0
    def create(self):
        body = reply_body(rpc(self.sock, compound([word(CREATE_SESSION) + hyper(self.clientid) + word(self.create_seq) + word(0) + chan + chan + word(0x40000000) + word(1) + word(0) + opaque(b'')])))
        r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == CREATE_SESSION
        st = r.word()
        if st == 0:
            self.sid, self.seqid = r.fixed(16), 0
            self.send([word(RECLAIM_COMPLETE) + word(0)])  # nothing to reclaim; now it may open
        return st
    def send(self, ops):
        self.seqid += 1
        return results(reply_body(rpc(self.sock, compound([seq(self.sid, self.seqid, 0)] + ops))))
    def open(self, name, claim=0):
        owner = word(OPEN) + word(0) + word(1) + word(0) + hyper(0) + opaque(self.name) + word(0)
        body = owner + word(claim) + (opaque(name) if claim == 0 else word(0))
        return self.send([word(PUTROOTFH), body, word(GETFH)])
    def read(self, fh, stateid, offset=0, count=4096):
        return self.send([word(22) + opaque(fh), word(READ) + stateid + hyper(offset) + word(count)])  # PUTFH, READ

host, port, name = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode(); wait = int(sys.argv[4]) if len(sys.argv) > 4 else 5
a, b = Client(b'client A'), Client(b'client B')
for c in (a, b): assert c.exchange() == 0 and c.create() == 0
st, ra = a.open(name); print(f'A OPEN {name.decode()} -> {st}, stateid {ra["stateid"][4:8].hex()}...'); fh = ra['fh']
st, rb = b.open(name); print(f'B OPEN {name.decode()} -> {st}, stateid {rb["stateid"][4:8].hex()}...')
print("B READ with A's stateid                  ->", b.read(fh, ra['stateid'])[0])
print("B READ with its own stateid              ->", b.read(fh, rb['stateid'])[0])
print("A READ with its own stateid              ->", a.read(fh, ra['stateid'])[0])
idle = [Client(b'idle client %d' % i) for i in range(6)]
for c in idle: assert c.exchange() == 0
ninth = Client(b'client I')
print('ninth EXCHANGE_ID with 8 records in use   ->', ninth.exchange())
t0 = time.time()
while time.time() - t0 < wait:
    time.sleep(1); b.send([word(PUTROOTFH)])  # B renews; A and the six idle ones say nothing
print(f'{wait} s later, B having renewed every second:')
print('ninth EXCHANGE_ID again                   ->', ninth.exchange())
print('A SEQUENCE on its session                 ->', a.send([word(PUTROOTFH)])[0])
print('A CREATE_SESSION on its clientid          ->', a.create())
print("B READ with its own stateid              ->", b.read(fh, rb['stateid'])[0])
old = a.clientid; a.exchange(); print(f'A EXCHANGE_ID again, same verifier -> clientid {a.clientid:x} ({"same" if a.clientid == old else "new"})'); a.create()
print('A OPEN with CLAIM_PREVIOUS                ->', a.open(name, claim=1)[0])
st, ra2 = a.open(name); print(f'A OPEN with CLAIM_NULL                    -> {st}, then READ ->', a.read(fh, ra2['stateid'])[0])
