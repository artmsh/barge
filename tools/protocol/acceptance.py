#!/usr/bin/env python3
"""Destructive fixture checks: run only against a disposable, writable barge export.

python3 tools/protocol/acceptance.py HOST PORT {capacity,extended,callback}
Uses synthetic owners and creates files prefixed barge-acceptance-. No production mounts.
"""
import os
import socket
import struct
import sys
import time


def word(v): return struct.pack('>I', v)
def hyper(v): return struct.pack('>Q', v)
def opaque(v): return word(len(v)) + v + b'\0' * (-len(v) % 4)


class Reader:
    def __init__(self, data): self.data, self.at = data, 0
    def fixed(self, n):
        assert self.at + n <= len(self.data)
        out = self.data[self.at:self.at+n]; self.at += n; return out
    def word(self): return struct.unpack('>I', self.fixed(4))[0]
    def hyper(self): return struct.unpack('>Q', self.fixed(8))[0]
    def opaque(self):
        n = self.word(); data = self.fixed(n); self.fixed(-n % 4); return data


class Client:
    def __init__(self, host, port, name=None, minor=2):
        self.sock = socket.create_connection((host, port), timeout=15)
        self.sock.settimeout(15)
        self.owner = name or b'accept-' + os.urandom(8).hex().encode()
        self.verifier, self.minor, self.xid = os.urandom(8), minor, 0
        self.sequence = 0
    def recv(self):
        def exact(n):
            data = b''
            while len(data) < n:
                chunk = self.sock.recv(n-len(data))
                if not chunk: raise EOFError
                data += chunk
            return data
        data = b''
        while True:
            mark = struct.unpack('>I', exact(4))[0]
            data += exact(mark & 0x7fffffff)
            if mark & 0x80000000: return data
    def call(self, ops):
        self.xid += 1
        body = word(self.xid)+word(0)+word(2)+word(100003)+word(4)+word(1)
        body += word(0)+opaque(b'')+word(0)+opaque(b'')
        body += opaque(b'acceptance')+word(self.minor)+word(len(ops))+b''.join(ops)
        self.sock.sendall(word(0x80000000 | len(body))+body)
        r = Reader(self.recv())
        assert r.word() == self.xid and r.word() == 1 and r.word() == 0
        r.word(); r.opaque(); assert r.word() == 0
        status = r.word(); r.opaque(); count = r.word()
        return status, count, r
    def exchange(self):
        st, _, r = self.call([word(42)+self.verifier+opaque(self.owner)+word(0)+word(0)+word(0)])
        assert r.word() == 42 and r.word() == st
        if not st: self.clientid, self.create_sequence = r.hyper(), r.word()
        return st
    def create(self, callback=False):
        chan = b''.join(word(v) for v in [0, 1<<20, 1<<20, 4096, 256, 64, 0])
        # AUTH_SYS callback credentials, accepted by Linux and barge.
        auth = word(1)+word(1)+word(0)+opaque(b'acceptance')+word(0)+word(0)+word(0)
        st, _, r = self.call([word(43)+hyper(self.clientid)+word(self.create_sequence)+word(2 if callback else 0)+chan+chan+word(0x40000000)+auth])
        assert st == 0 and r.word() == 43 and r.word() == 0
        self.session, self.sequence = r.fixed(16), 0
    def send(self, ops, cache=False):
        self.sequence += 1
        seq = word(53)+self.session+word(self.sequence)+word(0)+word(63)+word(cache)
        st, count, r = self.call([seq]+ops)
        assert r.word() == 53 and r.word() == 0
        assert r.fixed(16) == self.session and r.word() == self.sequence
        r.fixed(12); self.flags = r.word()
        return st, count-1, r
    def complete(self):
        st, _, r = self.send([word(58)+word(0)])
        assert r.word() == 58 and r.word() == st
        return st
    def start(self, callback=False, complete=True):
        assert self.exchange() == 0; self.create(callback)
        if complete: assert self.complete() == 0
        return self
    def where(self, name): return [word(24), word(15)+opaque(name)]
    def open(self, name, write=False, create=True, claim=0, fh=None):
        before = [word(22)+opaque(fh)] if fh is not None else [word(24)]
        how = word(18)+word(0)+word(3 if write else 1)+word(0)+hyper(self.clientid)+opaque(self.owner)
        how += word(1)+word(0)+word(2)+word(0)+word(2)+opaque(word(0o644)) if create else word(0)
        how += word(claim)+(opaque(name) if claim == 0 else word(0) if claim == 1 else b'')
        st, _, r = self.send(before+[how, word(10)])
        assert r.word() == (22 if fh is not None else 24) and r.word() == 0
        assert r.word() == 18 and r.word() == st
        if st: return st, None, None
        sid = r.fixed(16); r.fixed(20); r.word()
        r.fixed(4*r.word()); delegation = r.word()
        if delegation == 1:
            self.delegation = r.fixed(16); r.word(); r.fixed(12); r.opaque()
        else: assert delegation == 0
        assert r.word() == 10 and r.word() == 0
        return st, sid, r.opaque()
    def operation(self, fh, op, args):
        st, _, r = self.send([word(22)+opaque(fh), word(op)+args])
        assert r.word() == 22 and r.word() == 0
        assert r.word() == op and r.word() == st
        return st, r
    def close(self):
        if hasattr(self, 'session'):
            st, _, _ = self.call([word(44)+self.session]); assert st == 0
            st, _, _ = self.call([word(57)+hyper(self.clientid)])
            # Open state may still be held; close the socket and let the isolated server expire it.
            assert st in (0, 10074)
        self.sock.close()


def capacity(host, port):
    clients = [Client(host, port, b'capacity-'+str(i).encode()).start(complete=False) for i in range(64)]
    try:
        extra = Client(host, port, b'capacity-overflow')
        assert extra.exchange() == 10018
        cid = clients[0].clientid
        assert clients[0].exchange() == 0 and clients[0].clientid == cid
        for c in clients:
            st, _, r = c.send([word(24)]); assert st == 0
        print('64 live sessions, 65th RESOURCE, known-owner reuse and every session retained: PASS')
        extra.sock.close()
    finally:
        for c in clients: c.close()


def extended(host, port):
    c = Client(host, port).start()
    name = b'barge-acceptance-sparse'
    _, sid, fh = c.open(name, write=True)
    assert sid and fh
    st, _ = c.operation(fh, 59, sid+hyper(0)+hyper(16384)); assert st == 0, st
    st, _ = c.operation(fh, 38, sid+hyper(0)+word(2)+opaque(b'A'*4096)); assert st == 0
    st, _ = c.operation(fh, 38, sid+hyper(12288)+word(2)+opaque(b'B'*4096)); assert st == 0
    st, _ = c.operation(fh, 62, sid+hyper(4096)+hyper(8192)); assert st == 0, st
    for offset, what, expected_eof, expected_offset in [(0,0,0,0),(4096,1,0,4096),(4096,0,0,12288),(16385,0,None,None)]:
        st, r = c.operation(fh, 69, sid+hyper(offset)+word(what))
        if expected_eof is None: assert st == 6
        else: assert st == 0 and r.word() == expected_eof and r.hyper() == expected_offset
    st, r = c.operation(fh, 68, sid+hyper(4090)+word(24)); assert st == 0
    assert r.word() == 0 and r.word() == 1 and r.word() == 0 and r.hyper() == 4090
    assert r.opaque() == b'A'*6
    st, r = c.operation(fh, 68, sid+hyper(4096)+word(8192)); assert st == 0
    assert r.word() == 0 and r.word() == 1 and r.word() == 1 and r.hyper() == 4096 and r.hyper() == 8192
    st, r = c.operation(fh, 68, sid+hyper(16384)+word(24)); assert st == 0
    assert r.word() == 1 and r.word() == 1 and r.word() == 0 and r.hyper() == 16384 and r.opaque() == b''
    st, _ = c.operation(fh, 59, b'\xff'*16+hyper(0)+hyper(4096)); assert st == 10025
    st, _ = c.operation(fh, 59, sid+hyper(2**64-1)+hyper(4096)); assert st == 22
    _, target_sid, target_fh = c.open(b'barge-acceptance-clone', write=True)
    st, _, r = c.send([word(22)+opaque(fh),word(32),word(22)+opaque(target_fh),word(71)+sid+target_sid+hyper(0)+hyper(0)+hyper(4096)])
    assert st in (0,10004), st
    print('SEEK extents/EOF, ALLOCATE, DEALLOCATE zeroes, READ_PLUS data/EOF, invalid state/range: PASS')
    if st == 0:
        read_status, data = c.operation(target_fh,68,target_sid+hyper(0)+word(4096))
        assert read_status == 0 and data.word() == 1 and data.word() == 1 and data.word() == 0 and data.hyper() == 0 and data.opaque() == b'A'*4096
    print('CLONE:', 'supported' if st == 0 else 'filesystem NOTSUPP (expected on ext4)')
    c.close()


def callback(host, port):
    for minor in (1, 2):
        c = Client(host, port, minor=minor).start(callback=True)
        _, sid, fh = c.open(b'barge-acceptance-recall-'+str(minor).encode(), create=True)
        assert hasattr(c, 'delegation'), 'Linux read delegation required'
        # Another connection opens for write, breaking the server's read lease.
        other = Client(host, port, minor=minor).start()
        _, wsid, wfh = other.open(b'barge-acceptance-recall-'+str(minor).encode(),write=True,create=False)
        st, _ = other.operation(wfh,38,wsid+hyper(0)+word(2)+opaque(b'recall'))
        assert st == 10008, st
        r = Reader(c.recv())
        xid = r.word(); assert r.word() == 0; r.fixed(16)
        r.word(); r.opaque(); r.word(); r.opaque()
        tag = r.opaque(); assert tag == b'barge recall' and r.word() == minor
        assert r.word() == 0 and r.word() == 2 and r.word() == 11
        back_session = r.fixed(16); back_sequence = r.word(); slot = r.word(); highest = r.word()
        r.word(); assert r.word() == 0 and r.word() == 4
        assert r.fixed(16) == c.delegation and r.word() == 0 and r.opaque() == fh
        reply = word(xid)+word(1)+word(0)+word(0)+opaque(b'')+word(0)
        reply += word(0)+opaque(tag)+word(2)+word(11)+word(0)+back_session
        reply += word(back_sequence)+word(slot)+word(highest)+word(highest)+word(4)+word(0)
        c.sock.sendall(word(0x80000000 | len(reply))+reply)
        print('actual CB_COMPOUND minorversion', minor, 'PASS')
        # Return the delegation after acknowledging the real callback.
        c.operation(fh,8,c.delegation)
        c.close(); other.close()


if __name__ == '__main__':
    host, port, case = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    globals()[case](host, port)
