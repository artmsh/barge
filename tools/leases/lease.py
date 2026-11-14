#!/usr/bin/env python3
"""Stateid ownership, same-verifier EXCHANGE_ID reuse, and non-grace CLAIM_PREVIOUS refusal.

Part 7's tutorial keeps its own 8-client/hard-expiry copy (branch `part-13`);
64-client capacity and courtesy expiry live in `courtesy.py`. Exits 0 if every
check matches main, 1 otherwise.

usage: lease.py HOST PORT FILE"""
import socket, struct, sys, os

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

SEQUENCE, PUTROOTFH, PUTFH, GETFH, OPEN, READ, CLOSE = 53, 24, 22, 10, 18, 25, 4
CREATE_SESSION, EXCHANGE_ID, DESTROY_SESSION, DESTROY_CLIENTID, RECLAIM_COMPLETE = 43, 42, 44, 57, 58

def results(body):
    """status, {op: status}, and the decoded OPEN stateid / GETFH handle / READ data if present"""
    r = R(body); out = {}
    status = r.word(); r.opaque(); n = r.word()
    for _ in range(n):
        op = r.word(); st = r.word(); out[op] = st
        if st != 0: break
        if op == SEQUENCE: r.fixed(16); r.word(); r.word(); r.word(); r.word(); r.word()
        elif op == PUTROOTFH or op == PUTFH: pass
        elif op == GETFH: out['fh'] = r.opaque()
        elif op == OPEN:
            out['stateid'] = r.fixed(16); r.word(); r.hyper(); r.hyper(); r.word()
            for _ in range(r.word()): r.word()
            r.word()
        elif op == CLOSE: out['closed'] = r.fixed(16)
        elif op == READ: r.word(); out['data'] = r.opaque()
        else: break
    return status, out

def seq(sid, seqid, slot): return word(SEQUENCE) + sid + word(seqid) + word(slot) + word(15) + word(0)
chan = word(0) + word(1 << 20) + word(1 << 20) + word(4096) + word(16) + word(16) + word(0)

class Client:
    def __init__(self, host, port, name, verifier=None):
        self.sock = socket.create_connection((host, port), timeout=10); self.name = name
        self.verifier = verifier or os.urandom(8); self.seqid = 0
        self.clientid = None; self.create_seq = 0; self.sid = None
    def exchange(self):
        body = reply_body(rpc(self.sock, compound([word(EXCHANGE_ID) + self.verifier + opaque(self.name) + word(0) + word(0) + word(0)])))
        r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == EXCHANGE_ID
        st = r.word()
        if st: return st
        self.clientid, self.create_seq = r.hyper(), r.word(); return 0
    def create(self, complete=True):
        body = reply_body(rpc(self.sock, compound([word(CREATE_SESSION) + hyper(self.clientid) + word(self.create_seq) + word(0) + chan + chan + word(0x40000000) + word(1) + word(0) + opaque(b'')])))
        r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == CREATE_SESSION
        st = r.word()
        if st == 0:
            self.sid, self.seqid = r.fixed(16), 0
            if complete:
                rc, _ = self.send([word(RECLAIM_COMPLETE) + word(0)])  # nothing to reclaim; now it may open
                assert rc == 0, f'RECLAIM_COMPLETE -> {rc}'
        return st
    def send(self, ops):
        self.seqid += 1
        return results(reply_body(rpc(self.sock, compound([seq(self.sid, self.seqid, 0)] + ops))))
    def open(self, name, claim=0):
        owner = word(OPEN) + word(0) + word(1) + word(0) + hyper(0) + opaque(self.name) + word(0)
        body = owner + word(claim) + (opaque(name) if claim == 0 else word(0))
        return self.send([word(PUTROOTFH), body, word(GETFH)])
    def read(self, fh, stateid, offset=0, count=4096):
        return self.send([word(PUTFH) + opaque(fh), word(READ) + stateid + hyper(offset) + word(count)])
    def close(self, fh, stateid):
        return self.send([word(PUTFH) + opaque(fh), word(CLOSE) + word(0) + stateid])[0]
    def destroy(self):
        try:
            if self.sid is not None:
                rpc(self.sock, compound([word(DESTROY_SESSION) + self.sid]))
            if self.clientid is not None:
                rpc(self.sock, compound([word(DESTROY_CLIENTID) + hyper(self.clientid)]))
        except OSError:
            pass
        finally:
            self.sock.close()

def main():
    if len(sys.argv) < 4:
        sys.exit('usage: lease.py HOST PORT FILE')
    host, port, name = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode()
    a, b = Client(host, port, b'client A'), Client(host, port, b'client B')
    fh = state_a = state_b = None
    try:
        assert a.exchange() == 0 and a.create() == 0
        assert b.exchange() == 0 and b.create() == 0
        st_oa, ra = a.open(name); print(f'A OPEN {name.decode()} -> {st_oa}, stateid {ra["stateid"][4:8].hex()}...')
        assert st_oa == 0
        fh, state_a = ra['fh'], ra['stateid']
        st_ob, rb = b.open(name); print(f'B OPEN {name.decode()} -> {st_ob}, stateid {rb["stateid"][4:8].hex()}...')
        assert st_ob == 0
        state_b = rb['stateid']

        st_b_with_a = b.read(fh, state_a)[0]; print("B READ with A's stateid                  ->", st_b_with_a)
        st_b_own = b.read(fh, state_b)[0]; print("B READ with its own stateid              ->", st_b_own)
        st_a_own = a.read(fh, state_a)[0]; print("A READ with its own stateid              ->", st_a_own)

        old = a.clientid; st_ex2 = a.exchange(); reused = a.clientid == old
        print(f'A EXCHANGE_ID again, same verifier -> {st_ex2}, clientid {a.clientid:x} ({"same" if reused else "new"})')
        st_cr2 = a.create(complete=False)
        st_prev = a.open(name, claim=1)[0]; print('A OPEN with CLAIM_PREVIOUS                ->', st_prev)
        st_null, ra2 = a.open(name)
        if st_null == 0:
            state_a = ra2['stateid']
        st_a2 = a.read(fh, ra2['stateid'])[0] if st_null == 0 else None
        print(f'A OPEN with CLAIM_NULL                    -> {st_null}, then READ ->', st_a2)

        ok = (st_b_with_a == 10025 and st_b_own == 0 and st_a_own == 0
              and st_ex2 == 0 and reused and st_cr2 == 0
              and st_prev == 10033 and st_null == 0 and st_a2 == 0)
        if not ok:
            print('FAIL: expected B-with-A=10025, own reads=0, same clientid + CREATE_SESSION=0, CLAIM_PREVIOUS=10033, CLAIM_NULL+READ=0')
        sys.exit(0 if ok else 1)
    finally:
        if fh is not None:
            for c, stid in ((a, state_a), (b, state_b)):
                if stid is not None and c.sid is not None:
                    try: c.close(fh, stid)
                    except OSError: pass
        a.destroy(); b.destroy()

if __name__ == '__main__':
    main()
