#!/usr/bin/env python3
"""Two clients on two connections: each must keep its session while the other makes one."""
import socket, struct, sys, os

def word(v): return struct.pack('>I', v)
def hyper(v): return struct.pack('>Q', v)
def opaque(b): return word(len(b)) + b + b'\0' * (-len(b) % 4)

xid = 0x4a000000
def call(args, proc=1):
    global xid
    xid += 1
    body = word(xid) + word(0) + word(2) + word(100003) + word(4) + word(proc) + word(0) + opaque(b'') + word(0) + opaque(b'')
    return body + args

def compound(ops, tag=b'replay'):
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

def results(body):
    """status, [(op, status)...] of a COMPOUND reply body"""
    r = R(body)
    status = r.word(); r.opaque(); n = r.word()
    ops = []
    for _ in range(n):
        op = r.word(); st = r.word()
        ops.append((op, st))
        if st != 0: break
        if op == 53: r.fixed(16); r.word(); r.word(); r.word(); r.word(); r.word()
        elif op == 24: pass  # PUTROOTFH
        elif op == 9:
            for _ in range(r.word()): r.word()  # GETATTR: bitmap, then the attribute bytes
            r.opaque()
        else: break
    return status, ops

SEQUENCE, PUTROOTFH, GETATTR, GETFH = 53, 24, 9, 10
def seq(sid, seqid, slot, high, cachethis):
    return word(SEQUENCE) + sid + word(seqid) + word(slot) + word(high) + word(1 if cachethis else 0)
def getattr_(mask): return word(GETATTR) + word(1) + word(mask)

host, port = sys.argv[1], int(sys.argv[2])
chan = word(0) + word(1 << 20) + word(1 << 20) + word(4096) + word(16) + word(16) + word(0)

def exchange(sock, verifier, owner):
    body = reply_body(rpc(sock, compound([word(42) + verifier + opaque(owner) + word(0) + word(0) + word(0)])))
    r = R(body); st = r.word(); r.opaque(); r.word(); assert r.word() == 42
    st = r.word()
    if st: return st, None, None
    return 0, r.hyper(), r.word()

def create(sock, clientid, seq):
    body = reply_body(rpc(sock, compound([word(43) + hyper(clientid) + word(seq) + word(0) + chan + chan + word(0x40000000) + word(1) + word(0) + opaque(b'')])))
    r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == 43
    st = r.word()
    return st, (r.fixed(16) if st == 0 else None)

def ping(sock, sid, seqid, slot):
    st, ops = results(reply_body(rpc(sock, compound([seq(sid, seqid, slot, 15, False), word(PUTROOTFH)]))))
    return st

def destroy_clientid(sock, clientid):
    st, ops = results(reply_body(rpc(sock, compound([word(57) + hyper(clientid)]))))
    return ops[0][1]

a = socket.create_connection((host, port)); b = socket.create_connection((host, port))
va, vb = os.urandom(8), os.urandom(8)
_, ca, sa = exchange(a, va, b'client A'); print(f'A: clientid {ca:x}, next CREATE_SESSION seq {sa}')
_, cb, sb = exchange(b, vb, b'client B'); print(f'B: clientid {cb:x}, next CREATE_SESSION seq {sb}')
print('  distinct clientids:', ca != cb)
_, sid_a = create(a, ca, sa); print(f'A: session {sid_a[:8].hex()}')
_, sid_b = create(b, cb, sb); print(f'B: session {sid_b[:8].hex()}')
print('A SEQUENCE slot 0 seq 1 after B made its session ->', ping(a, sid_a, 1, 0))
print('B SEQUENCE slot 0 seq 1                          ->', ping(b, sid_b, 1, 0))
print('A SEQUENCE slot 0 seq 2                          ->', ping(a, sid_a, 2, 0))
_, ca2, sa2 = exchange(a, va, b'client A'); print(f'A EXCHANGE_ID again, same verifier -> clientid {ca2:x} ({"same" if ca2 == ca else "DIFFERENT"}), seq {sa2}')
st, sid_a2 = create(a, ca, sa); print(f'A CREATE_SESSION seq {sa} again -> status {st}, session {sid_a2[:8].hex() if sid_a2 else None} ({"same" if sid_a2 == sid_a else "DIFFERENT"})')
st, _ = create(a, ca, sa + 5); print(f'A CREATE_SESSION seq {sa + 5} -> status {st}')
print('A DESTROY_CLIENTID while its session lives       ->', destroy_clientid(a, ca))
_, ca3, sa3 = exchange(a, os.urandom(8), b'client A'); print(f'A EXCHANGE_ID with a new verifier (restart) -> clientid {ca3:x} ({"same" if ca3 == ca else "new"}), seq {sa3}')
print('A SEQUENCE on the old session after the restart  ->', ping(a, sid_a, 3, 0))
print('B SEQUENCE slot 0 seq 2, untouched by all that   ->', ping(b, sid_b, 2, 0))
