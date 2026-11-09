#!/usr/bin/env python3
"""Courtesy: a client silent for a lease keeps its record, session and opens and is renewed by its next SEQUENCE;
ten leases of silence, or a new EXCHANGE_ID with the table full of silent clients, release one.

usage: courtesy.py HOST PORT FILE LEASE {renew|ten|ninth}   (barge started with LEASE as its fifth argument)"""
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

SEQUENCE, PUTROOTFH, GETFH, OPEN, READ, CREATE_SESSION, EXCHANGE_ID, RECLAIM_COMPLETE = 53, 24, 10, 18, 25, 43, 42, 58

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
            self.send([word(RECLAIM_COMPLETE) + word(0)])  # §18.51.3: nothing to reclaim; without it every OPEN is NFS4ERR_GRACE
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


host, port, name, lease, phase = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode(), int(sys.argv[4]), sys.argv[5]

def session_client(label):
    c = Client(label)
    assert c.exchange() == 0 and c.create() == 0
    return c

def silent(seconds, keep=()):
    """Sleep `seconds`, sending one SEQUENCE a second for the clients in `keep`."""
    t0 = time.time()
    while time.time() - t0 < seconds:
        time.sleep(1)
        for c in keep: c.send([word(PUTROOTFH)])

if phase == 'renew':
    a = session_client(b'client A')
    st, ra = a.open(name); fh = ra['fh']
    print('A OPEN, READ                              ->', st, a.read(fh, ra['stateid'])[0])
    silent(lease + 3)
    print(f'A silent for {lease + 3} s (lease {lease} s): SEQUENCE ->', a.send([word(PUTROOTFH)])[0])
    print('A READ with the stateid from before       ->', a.read(fh, ra['stateid'])[0])
    print('A CLOSE is not needed; second SEQUENCE    ->', a.send([word(PUTROOTFH)])[0])
elif phase == 'ten':
    c = session_client(b'client C')
    st, rc = c.open(name); fh = rc['fh']
    print('C OPEN                                    ->', st)
    silent(10 * lease - 2)
    print(f'C silent for {10 * lease - 2} s (under ten leases): READ ->', c.read(fh, rc['stateid'])[0], '(this renews it)')
    silent(10 * lease + 3)
    print(f'C silent for {10 * lease + 3} s (over ten leases): SEQUENCE ->', c.send([word(PUTROOTFH)])[0])
    print('C CREATE_SESSION on its clientid          ->', c.create())
elif phase == 'ninth':
    clients = [session_client(b'client %d' % i) for i in range(64)]
    st, r0 = clients[0].open(name); fh = r0['fh']
    ninth = Client(b'client extra')
    print('65th EXCHANGE_ID, 64 live clients     ->', ninth.exchange())
    silent(lease + 3, keep=clients[:1] + clients[63:])   # 0 (with an open) and 63 stay live; 1-62 go courtesy
    print(f'{lease + 3} s later, clients 1-62 silent:')
    print('65th EXCHANGE_ID                         ->', ninth.exchange())
    print('client 0 READ (open held, live)           ->', clients[0].read(fh, r0['stateid'])[0])
    answers = [c.send([word(PUTROOTFH)])[0] for c in clients[1:63]]
    print('clients 1-62 SEQUENCE                      ->', answers, '(10052 = its record went to the ninth)')
