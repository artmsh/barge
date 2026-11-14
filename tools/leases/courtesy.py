#!/usr/bin/env python3
"""Courtesy: a client silent for a lease keeps its record, session and opens and is renewed by its next SEQUENCE;
after ten leases of silence an open-less courtesy client is released, while an open-holding courtesy client
survives until another EXCHANGE_ID takes its record or a conflicting OPEN needs it. Exits 0 on pass.

usage: courtesy.py HOST PORT FILE LEASE {renew|ten|full}   (barge started with LEASE as its fifth argument)"""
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
                rc, _ = self.send([word(RECLAIM_COMPLETE) + word(0)])  # §18.51.3: nothing to reclaim; without it every OPEN is NFS4ERR_GRACE
                assert rc == 0, f'RECLAIM_COMPLETE -> {rc}'
        return st
    def send(self, ops):
        self.seqid += 1
        return results(reply_body(rpc(self.sock, compound([seq(self.sid, self.seqid, 0)] + ops))))
    def open(self, name, claim=0, access=1, deny=0):
        owner = word(OPEN) + word(0) + word(access) + word(deny) + hyper(0) + opaque(self.name) + word(0)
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


def session_client(host, port, label):
    c = Client(host, port, label)
    assert c.exchange() == 0 and c.create() == 0
    return c

def silent(seconds, keep=()):
    """Sleep `seconds`, sending one SEQUENCE a second for the clients in `keep`."""
    t0 = time.time()
    while time.time() - t0 < seconds:
        time.sleep(1)
        for c in keep: c.send([word(PUTROOTFH)])

def run_renew(host, port, name, lease):
    a = session_client(host, port, b'client A')
    fh = state_a = None
    try:
        st_open, ra = a.open(name); assert st_open == 0
        fh, state_a = ra['fh'], ra['stateid']
        st_r1 = a.read(fh, state_a)[0]
        print('A OPEN, READ                              ->', st_open, st_r1)
        silent(lease + 3)
        st_seq1 = a.send([word(PUTROOTFH)])[0]
        print(f'A silent for {lease + 3} s (lease {lease} s): SEQUENCE ->', st_seq1)
        st_r2 = a.read(fh, state_a)[0]
        print('A READ with the stateid from before       ->', st_r2)
        st_seq2 = a.send([word(PUTROOTFH)])[0]
        print('A CLOSE is not needed; second SEQUENCE    ->', st_seq2)
        ok = st_open == 0 and st_r1 == 0 and st_seq1 == 0 and st_r2 == 0 and st_seq2 == 0
        if not ok:
            print('FAIL: expected all OK (0) across courtesy renewal')
        return ok
    finally:
        if fh is not None and state_a is not None:
            try: a.close(fh, state_a)
            except OSError: pass
        a.destroy()

def run_ten(host, port, name, lease):
    empty = session_client(host, port, b'client empty')
    holder = session_client(host, port, b'client holder')
    challenger = None
    fh = state_h = state_ch = None
    holder_alive = True
    try:
        st_ho, rh = holder.open(name); assert st_ho == 0
        fh, state_h = rh['fh'], rh['stateid']
        print('holder OPEN (empty has no opens)          ->', st_ho)

        silent(10 * lease - 2)
        st_empty_mid = empty.send([word(PUTROOTFH)])[0]
        st_hold_mid = holder.read(fh, state_h)[0]
        print(f'silent {10 * lease - 2} s (< 10 leases): empty SEQUENCE -> {st_empty_mid}, holder READ -> {st_hold_mid} (both renewed)')

        silent(10 * lease + 3)
        st_empty_late = empty.send([word(PUTROOTFH)])[0]
        st_empty_cs = empty.create()
        st_hold_late = holder.read(fh, state_h)[0]
        print(f'silent {10 * lease + 3} s (> 10 leases): empty SEQUENCE -> {st_empty_late}, CREATE_SESSION -> {st_empty_cs}')
        print(f'silent {10 * lease + 3} s (> 10 leases): holder READ    -> {st_hold_late} (open keeps courtesy client)')

        challenger = session_client(host, port, b'client challenger')
        st_live_conflict, _ = challenger.open(name, access=1, deny=1)
        print('challenger OPEN deny=READ vs live holder  ->', st_live_conflict)

        silent(lease + 3, keep=[challenger])
        st_courtesy_open, rch = challenger.open(name, access=1, deny=1)
        if st_courtesy_open == 0:
            state_ch = rch['stateid']
            holder_alive = False
        print(f'{lease + 3} s later, holder courtesy: OPEN deny=READ -> {st_courtesy_open}')
        st_hold_evicted = holder.send([word(PUTROOTFH)])[0]
        print('holder SEQUENCE after conflicting OPEN    ->', st_hold_evicted)

        ok = (st_empty_mid == 0 and st_hold_mid == 0
              and st_empty_late == 10052 and st_empty_cs == 10022
              and st_hold_late == 0
              and st_live_conflict == 10015 and st_courtesy_open == 0
              and st_hold_evicted == 10052)
        if not ok:
            print('FAIL: expected empty expiry=10052/10022, holder survival=0, live conflict=10015, courtesy conflict release=0/10052')
        return ok
    finally:
        if fh is not None:
            if state_ch is not None and challenger is not None:
                try: challenger.close(fh, state_ch)
                except OSError: pass
            if holder_alive and state_h is not None:
                try: holder.close(fh, state_h)
                except OSError: pass
        for c in (empty, holder, challenger):
            if c is not None: c.destroy()

def run_full(host, port, name, lease):
    clients = [session_client(host, port, b'client %d' % i) for i in range(64)]
    extra = Client(host, port, b'client extra')
    fh = state_0 = None
    try:
        st0, r0 = clients[0].open(name); assert st0 == 0
        fh, state_0 = r0['fh'], r0['stateid']
        st_65_busy = extra.exchange()
        print('65th EXCHANGE_ID, 64 live clients         ->', st_65_busy)
        silent(lease + 3, keep=clients[:1] + clients[63:])   # 0 (with an open) and 63 stay live; 1-62 go courtesy
        print(f'{lease + 3} s later, clients 1-62 silent:')
        st_65_free = extra.exchange()
        print('65th EXCHANGE_ID                          ->', st_65_free)
        st_c0_read = clients[0].read(fh, state_0)[0]
        print('client 0 READ (open held, live)           ->', st_c0_read)
        answers = [c.send([word(PUTROOTFH)])[0] for c in clients[1:63]]
        print('clients 1-62 SEQUENCE                     ->', answers, '(10052 = the record the 65th EXCHANGE_ID took)')
        ok = (st_65_busy == 10018 and st_65_free == 0 and st_c0_read == 0
              and answers.count(10052) == 1 and answers.count(0) == 61)
        if not ok:
            print('FAIL: expected 65th RESOURCE (10018) then OK (0), client 0 READ 0, one 10052 and 61 OKs')
        return ok
    finally:
        if fh is not None and state_0 is not None:
            try: clients[0].close(fh, state_0)
            except OSError: pass
        for c in clients + [extra]:
            c.destroy()

def main():
    if len(sys.argv) < 6 or sys.argv[5] not in ('renew', 'ten', 'full'):
        sys.exit('usage: courtesy.py HOST PORT FILE LEASE {renew|ten|full}')
    host, port, name, lease, phase = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode(), int(sys.argv[4]), sys.argv[5]
    fn = {'renew': run_renew, 'ten': run_ten, 'full': run_full}[phase]
    sys.exit(0 if fn(host, port, name, lease) else 1)

if __name__ == '__main__':
    main()
