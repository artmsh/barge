#!/usr/bin/env python3
"""A client that misbehaves on purpose: retries, skips and overruns slots against barge."""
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
        elif op in (24, 15): pass  # PUTROOTFH, LOOKUP
        elif op == 9:
            for _ in range(r.word()): r.word()  # GETATTR: bitmap, then the attribute bytes
            r.opaque()
        else: break
    return status, ops

SEQUENCE, PUTROOTFH, GETATTR, GETFH, LOOKUP, READ = 53, 24, 9, 10, 15, 25
def seq(sid, seqid, slot, high, cachethis):
    return word(SEQUENCE) + sid + word(seqid) + word(slot) + word(high) + word(1 if cachethis else 0)
def getattr_(mask): return word(GETATTR) + word(1) + word(mask)

host, port = sys.argv[1], int(sys.argv[2])
sock = socket.create_connection((host, port))
# EXCHANGE_ID
body = reply_body(rpc(sock, compound([word(42) + os.urandom(8) + opaque(b'replay.py') + word(0) + word(0) + word(0)])))
r = R(body); assert r.word() == 0; r.opaque(); r.word(); assert r.word() == 42 and r.word() == 0
clientid = r.hyper()
# CREATE_SESSION asking for 16 slots
chan = word(0) + word(1 << 20) + word(1 << 20) + word(4096) + word(16) + word(16) + word(0)
body = reply_body(rpc(sock, compound([word(43) + hyper(clientid) + word(1) + word(0) + chan + chan + word(0x40000000) + word(1) + word(0) + opaque(b'')])))
r = R(body); assert r.word() == 0; r.opaque(); r.word(); assert r.word() == 43 and r.word() == 0
sid = r.fixed(16); r.word(); r.word(); r.word(); r.word(); r.word(); r.word(); r.word(); granted = r.word()
print(f'session {sid[:4].hex()}, {granted} slots granted')

def show(label, body):
    st, ops = results(body)
    print(f'{label:<44} status {st:<6} ops {[(o, s) for o, s in ops]}  {len(body)} bytes')
    return body

if sys.argv[3:] == ['--false-retry']:
    # RFC 8881 §2.10.6.1.3.1: slot 0 seq 1 again, but the GETATTR mask differs -> seq_false_retry
    first = show('slot 0 seq 1 cachethis, PUTROOTFH GETATTR', reply_body(rpc(sock, compound([seq(sid, 1, 0, 15, True), word(PUTROOTFH), getattr_(1 << 1)]))))
    show('slot 0 seq 1 again, other mask -> false_retry', reply_body(rpc(sock, compound([seq(sid, 1, 0, 15, True), word(PUTROOTFH), getattr_(1 << 3)]))))
    again = reply_body(rpc(sock, compound([seq(sid, 1, 0, 15, True), word(PUTROOTFH), getattr_(1 << 1)])))
    print('  original retry still replays identically:', first == again)
    show('slot 0 seq 2 -> fine', reply_body(rpc(sock, compound([seq(sid, 2, 0, 15, True), word(PUTROOTFH)]))))
    sys.exit()
# 1. a cached compound, then the same request again: the reply must be byte-identical
first = show('slot 0 seq 1 cachethis, PUTROOTFH GETATTR', reply_body(rpc(sock, compound([seq(sid, 1, 0, 15, True), word(PUTROOTFH), getattr_(1 << 1)]))))
again = show('slot 0 seq 1 again', reply_body(rpc(sock, compound([seq(sid, 1, 0, 15, True), word(PUTROOTFH), getattr_(1 << 1)]))))
print('  replay identical:', first == again)
# 2. an uncached compound, retried
show('slot 1 seq 1 no cachethis', reply_body(rpc(sock, compound([seq(sid, 1, 1, 15, False), word(PUTROOTFH), getattr_(1 << 1)]))))
show('slot 1 seq 1 again -> retry_uncached_rep', reply_body(rpc(sock, compound([seq(sid, 1, 1, 15, False), word(PUTROOTFH), getattr_(1 << 1)]))))
# 3. the sequence skips a number
show('slot 0 seq 3 -> seq_misordered', reply_body(rpc(sock, compound([seq(sid, 3, 0, 15, True), word(PUTROOTFH)]))))
show('slot 0 seq 2 -> fine', reply_body(rpc(sock, compound([seq(sid, 2, 0, 15, True), word(PUTROOTFH)]))))
# 4. a slot past the grant
show(f'slot {granted} -> badslot', reply_body(rpc(sock, compound([seq(sid, 1, granted, 15, True), word(PUTROOTFH)]))))
# 5. a reply too big for the cache, asked to be cached: one 8 KiB READ of big.bin, anonymous stateid
anonymous = word(0) + b'\0' * 12
show('slot 2 seq 1 cachethis, 8 KiB READ', reply_body(rpc(sock, compound([seq(sid, 1, 2, 15, True), word(PUTROOTFH), word(LOOKUP) + opaque(b'big.bin'), word(READ) + anonymous + hyper(0) + word(8192)]))))
