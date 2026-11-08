#!/usr/bin/env python3
"""vNFS as its own NFSv4.1/4.2 client: vread batches OPEN; READ (with the current stateid); CLOSE; RESTOREFH per file into one compound; vsscopy does the paper's Server Side Copy with the 4.2 COPY operation; vcopy is the read-then-write baseline.

vread.py check BARGE DIR          start BARGE on 20490 exporting DIR (read-write) and walk the protocol checks against it
vread.py bench HOST DIR COUNT D   read COUNT 1 KiB files in DIR, D per compound, from HOST:20490; print the time
vread.py sscopy HOST DIR COUNT D  server-side COPY each of COUNT files to name+'.c', D per compound
vread.py vcopy HOST DIR COUNT D   copy the same COUNT files through the client (READ then WRITE), D per compound
vread.py posix PATH COUNT         the same COUNT files through the kernel client at PATH, open/read/close each
vread.py make DIR COUNT           write the COUNT files vread reads: f0000.. of 1,024 bytes each"""
import socket, struct, sys, os, time, subprocess

def word(v): return struct.pack('>I', v)
def hyper(v): return struct.pack('>Q', v)
def opaque(b): return word(len(b)) + b + b'\0' * (-len(b) % 4)

xid = 0x56000000
def call(args, proc=1):
    global xid
    xid += 1
    body = word(xid) + word(0) + word(2) + word(100003) + word(4) + word(proc) + word(0) + opaque(b'') + word(0) + opaque(b'')
    return body + args

def compound(ops, tag=b'vread', minor=2):
    return call(opaque(tag) + word(minor) + word(len(ops)) + b''.join(ops))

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

SEQUENCE, PUTROOTFH, PUTFH, GETFH, OPEN, READ, CLOSE, LOOKUP, SAVEFH, RESTOREFH = 53, 24, 22, 10, 18, 25, 4, 15, 32, 31
CREATE_SESSION, EXCHANGE_ID, RECLAIM_COMPLETE, DESTROY_SESSION, DESTROY_CLIENTID = 43, 42, 58, 44, 57
COMMIT, WRITE, ALLOCATE, COPY, READ_PLUS, SEEK = 5, 38, 59, 60, 68, 69  # COMMIT and WRITE are 4.1; the rest are 4.2 (RFC 7862 §15)
CURRENT = word(1) + b'\0' * 12  # §8.2.3: the stateid the last operation returned
file_size = 1024

def results(body):
    """the compound's status, the list of (op, status) it answered, and what the answers carried: 'fh', 'stateid', 'data' (a list)"""
    r = R(body); out = {'data': []}; ops = []
    status = r.word(); r.opaque(); n = r.word()
    for _ in range(n):
        op = r.word(); st = r.word(); ops.append((op, st))
        if st != 0: break
        if op == SEQUENCE: r.fixed(16); r.word(); r.word(); r.word(); r.word(); r.word()
        elif op == GETFH: out['fh'] = r.opaque()
        elif op == OPEN:
            out['stateid'] = r.fixed(16); r.word(); r.hyper(); r.hyper(); r.word()
            for _ in range(r.word()): r.word()
            r.word()
            out.setdefault('stateids', []).append(out['stateid'])
        elif op == READ: r.word(); out['data'].append(r.opaque())
        elif op == WRITE:
            out.setdefault('written', []).append(r.word()); r.word(); r.fixed(8)
        elif op == COPY:
            for _ in range(r.word()): r.fixed(16)      # wr_callback_id<1>: absent when synchronous
            out.setdefault('copied', []).append(r.hyper())  # wr_count
            r.word(); r.fixed(8); r.word(); r.word()   # committed, writeverf, cr_consecutive, cr_synchronous
        elif op == COMMIT: r.fixed(8)  # COMMIT4resok: the write verifier
        elif op == CLOSE: out['closed'] = r.fixed(16)
        elif op in (PUTROOTFH, PUTFH, LOOKUP, SAVEFH, RESTOREFH, RECLAIM_COMPLETE): pass
        else: break
    return status, ops, out

def seq(sid, seqid, slot, cachethis=False): return word(SEQUENCE) + sid + word(seqid) + word(slot) + word(15) + word(cachethis)
chan = word(0) + word(1 << 20) + word((1 << 20) + 4096) + word(4096) + word(1024) + word(16) + word(0)  # 1 MiB each way, asks for 1,024 ops

class Client:
    def __init__(self, host, name=b'vread'):
        self.sock = socket.create_connection((host, 20490)); self.name = name; self.verifier = os.urandom(8)
    def start(self):
        body = reply_body(rpc(self.sock, compound([word(EXCHANGE_ID) + self.verifier + opaque(self.name) + word(0) + word(0) + word(0)])))
        r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == EXCHANGE_ID and r.word() == 0
        clientid, create_seq = r.hyper(), r.word()
        self.clientid = clientid
        body = reply_body(rpc(self.sock, compound([word(CREATE_SESSION) + hyper(clientid) + word(create_seq) + word(0) + chan + chan + word(0x40000000) + word(1) + word(0) + opaque(b'')])))
        r = R(body); r.word(); r.opaque(); r.word(); assert r.word() == CREATE_SESSION and r.word() == 0
        self.sid, self.seqid = r.fixed(16), 0
        r.word(); r.word(); r.word(); r.word(); r.word(); r.word()  # sequence, flags, then the fore channel: headerpad, request, response, cached
        self.max_ops = r.word()
        st, ops, out = self.send([word(RECLAIM_COMPLETE) + word(0)])
        assert st == 0, st
        return self
    def goodbye(self):  # §8.4.3: leave no record behind. DESTROY_SESSION then DESTROY_CLIENTID, as records.py's holder does on SIGTERM
        try:
            rpc(self.sock, compound([word(DESTROY_SESSION) + self.sid]))
            rpc(self.sock, compound([word(DESTROY_CLIENTID) + hyper(self.clientid)]))
        except (OSError, EOFError): pass
    def send(self, ops, cachethis=False):
        self.seqid += 1
        st, answered, out = results(reply_body(rpc(self.sock, compound([seq(self.sid, self.seqid, 0, cachethis)] + ops))))
        if answered and answered[0][1] != 0: self.seqid -= 1  # a SEQUENCE that failed did not use the slot's sequence number
        return st, answered, out
    def lookup(self, path):
        """the filehandle of a path below the root"""
        ops = [word(PUTROOTFH)] + [word(LOOKUP) + opaque(p.encode()) for p in path.split('/') if p] + [word(GETFH)]
        st, _, out = self.send(ops)
        assert st == 0, (path, st)
        return out['fh']
    def open(self, name): return word(OPEN) + word(0) + word(1) + word(0) + hyper(0) + opaque(self.name) + word(0) + word(0) + opaque(name)
    def vread(self, dirfh, names, count=file_size):
        """one compound: PUTFH dir; SAVEFH; then OPEN name; READ 0..count with the current stateid; CLOSE with it; RESTOREFH, per name"""
        ops = [word(PUTFH) + opaque(dirfh), word(SAVEFH)]
        for name in names:
            ops += [self.open(name), word(READ) + CURRENT + hyper(0) + word(count), word(CLOSE) + word(0) + CURRENT, word(RESTOREFH)]
        return self.send(ops)

    ANON = b'\0' * 16  # the anonymous stateid (§8.2.3): seqid 0, other all zero; valid for a READ

    def opencreate(self, name, access=2):
        """OPEN4_CREATE of name in the current directory, UNCHECKED, for write; returns a write stateid"""
        return (word(OPEN) + word(0) + word(access) + word(0) + hyper(0) + opaque(self.name)
                + word(1) + word(0)          # opentype OPEN4_CREATE, createmode UNCHECKED4
                + word(0) + opaque(b'')      # createattrs: empty bitmap, empty attrlist
                + word(0) + opaque(name))    # claim CLAIM_NULL, the name

    def copy(self, src_sid, dst_sid, count=0):
        """COPY (RFC 7862 §15.2): SAVED_FH is the source, CURRENT_FH the destination;
           offsets 0, count 0 means the whole file, synchronous, no source server (intra-server)"""
        return (word(COPY) + src_sid + dst_sid + hyper(0) + hyper(0) + hyper(count)
                + word(1) + word(1) + word(0))

    def vsscopy(self, dirfh, names):
        """Server Side Copy of each name to name+b'.c', per batch: one compound opens the
           destinations, a second copies into them (source read anonymously) and closes them."""
        ops = []
        for n in names: ops += [word(PUTFH) + opaque(dirfh), self.opencreate(n + b'.c')]
        st, _, out = self.send(ops); assert st == 0, (st, 'open dests')
        dsids = out['stateids']
        ops = []
        for n, dsid in zip(names, dsids):
            ops += [word(PUTFH) + opaque(dirfh), word(LOOKUP) + opaque(n), word(SAVEFH),
                    word(PUTFH) + opaque(dirfh), word(LOOKUP) + opaque(n + b'.c'),
                    self.copy(self.ANON, dsid), word(COMMIT) + hyper(0) + word(0),  # the COMMIT every sync COPY carries
                    word(CLOSE) + word(0) + dsid]
        return self.send(ops)

    def vcopy(self, dirfh, names, size=file_size):
        """the baseline vNFS copy without SSC: the data crosses the network twice. Three compounds
           per batch — open the destinations, READ the sources, then WRITE the bytes back and close."""
        ops = []
        for n in names: ops += [word(PUTFH) + opaque(dirfh), self.opencreate(n + b'.c')]
        st, _, out = self.send(ops); assert st == 0, (st, 'open dests')
        dsids = out['stateids']
        ops = []
        for n in names:
            ops += [word(PUTFH) + opaque(dirfh), word(LOOKUP) + opaque(n), word(READ) + self.ANON + hyper(0) + word(size)]
        st, _, out = self.send(ops); assert st == 0, (st, 'read sources')
        datas = out['data']
        ops = []
        for n, data, dsid in zip(names, datas, dsids):
            ops += [word(PUTFH) + opaque(dirfh), word(LOOKUP) + opaque(n + b'.c'),
                    word(WRITE) + dsid + hyper(0) + word(2) + opaque(data),  # stable_how FILE_SYNC4
                    word(CLOSE) + word(0) + dsid]
        return self.send(ops)

def content(i): return (f'{i:04d}' + 'x' * (file_size - 5) + '\n').encode()
def fname(i): return f'f{i:04d}'

mode = sys.argv[1]
if mode == 'make':
    d, count = sys.argv[2], int(sys.argv[3])
    os.makedirs(d, exist_ok=True)
    for i in range(count):
        with open(os.path.join(d, fname(i)), 'wb') as f: f.write(content(i))
    print(f'{count} files of {file_size} bytes in {d}')

elif mode == 'posix':  # the kernel client: open, read, close, one file at a time
    path, count = sys.argv[2], int(sys.argv[3])
    t0 = time.time(); bad = 0
    for i in range(count):
        with open(os.path.join(path, fname(i)), 'rb') as f: bad += f.read() != content(i)
    t = time.time() - t0
    print(f'kernel client: {count} files in {t:.3f} s, {t / count * 1000:.2f} ms per file, {bad} wrong')

elif mode == 'bench':  # vread from a client of our own, D files per compound
    host, d, count, degree = sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
    c = Client(host).start(); dirfh = c.lookup(d)
    t0 = time.time(); bad = 0; compounds = 0
    for start in range(0, count, degree):
        names = [fname(i).encode() for i in range(start, min(start + degree, count))]
        st, ops, out = c.vread(dirfh, names); compounds += 1
        assert st == 0, (start, st, ops[-1])
        bad += sum(data != content(start + k) for k, data in enumerate(out['data']))
    t = time.time() - t0
    c.goodbye()
    print(f'vread, {degree:3d} per compound: {count} files in {t:.3f} s, {t / count * 1000:.2f} ms per file, {compounds} compounds, {bad} wrong')

elif mode == 'sscopy':  # server-side COPY of count files, degree copies per compound-pair
    host, dname, count, degree = sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
    c = Client(host).start(); dirfh = c.lookup(dname)
    t0 = time.time()
    for start in range(0, count, degree):
        names = [fname(i).encode() for i in range(start, min(start + degree, count))]
        st, ops, out = c.vsscopy(dirfh, names); assert st == 0, (start, st)
    t = time.time() - t0; c.goodbye()
    print(f'vsscopy, {degree:3d} per compound: {count} files in {t:.3f} s, {t / count * 1000:.2f} ms per file')

elif mode == 'vcopy':  # client-side copy (read then write) of count files, degree per compound-triple
    host, dname, count, degree = sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
    c = Client(host).start(); dirfh = c.lookup(dname)
    t0 = time.time()
    for start in range(0, count, degree):
        names = [fname(i).encode() for i in range(start, min(start + degree, count))]
        st, ops, out = c.vcopy(dirfh, names); assert st == 0, (start, st)
    t = time.time() - t0; c.goodbye()
    print(f'vcopy,   {degree:3d} per compound: {count} files in {t:.3f} s, {t / count * 1000:.2f} ms per file')

elif mode == 'check':  # the protocol, block by block, against a barge started here
    barge, d = sys.argv[2], sys.argv[3]
    os.makedirs(os.path.join(d, 'vread'), exist_ok=True)
    for i in range(64):
        with open(os.path.join(d, 'vread', fname(i)), 'wb') as f: f.write(content(i))
    for f in os.listdir(os.path.join(d, 'vread')):
        if f.endswith('.c'): os.remove(os.path.join(d, 'vread', f))
    log = open('vread.log', 'w')
    srv = subprocess.Popen([barge, '20490', d, '4', '64', '90', '1'], stdout=log, stderr=log)  # writable, for COPY
    time.sleep(0.5)
    def show(label, v): print(f'{label:58} -> {v}', flush=True)
    def first(out): return out['data'][0][:6] if out['data'] else b'nothing'
    try:
        c = Client('127.0.0.1').start()
        show('ops per compound granted', c.max_ops)
        dirfh = c.lookup('vread')
        st, ops, out = c.send([word(PUTFH) + opaque(dirfh), c.open(b'f0000'), word(READ) + CURRENT + hyper(0) + word(16), word(CLOSE) + word(0) + CURRENT])
        show('OPEN; READ with the current stateid; CLOSE with it', f'{st}, read {first(out)}')
        st, ops, out = c.send([word(PUTFH) + opaque(dirfh), c.open(b'f0000'), word(PUTFH) + opaque(dirfh), word(LOOKUP) + opaque(b'f0000'), word(READ) + CURRENT + hyper(0) + word(16)])
        show('OPEN; PUTFH; LOOKUP; READ with the current stateid', f'{st} at op {len(ops)}')
        st, ops, out = c.send([word(PUTROOTFH), word(LOOKUP) + opaque(b'README.txt'), word(READ) + CURRENT + hyper(0) + word(16)])
        show('READ with the current stateid, nothing returned one', st)
        st, ops, out = c.send([word(PUTFH) + opaque(dirfh), c.open(b'f0001'), word(SAVEFH), word(PUTROOTFH), word(LOOKUP) + opaque(b'README.txt'), word(RESTOREFH), word(READ) + CURRENT + hyper(0) + word(16), word(CLOSE) + word(0) + CURRENT])
        show('OPEN; SAVEFH; PUTROOTFH; LOOKUP; RESTOREFH; READ; CLOSE', f'{st}, read {first(out)}')
        st, ops, out = c.send([word(PUTFH) + opaque(dirfh), c.open(b'f0002'), word(CLOSE) + word(0) + CURRENT, word(CLOSE) + word(0) + CURRENT])
        show('CLOSE with the current stateid, twice', f'{st} at op {len(ops)}')
        st, ops, out = c.vread(dirfh, [b'f0003', b'f0004', b'f0005'])
        show('three files in one compound', f'{st}, {len(ops)} ops, {[x[:4] for x in out["data"]]}')
        st, ops, out = c.vread(dirfh, [b'f0006', b'missing', b'f0007'])
        show('three files, the second missing', f'{st} at op {len(ops)}, {[x[:4] for x in out["data"]]}')
        st, ops, out = c.send([word(PUTROOTFH)] * (c.max_ops))
        show(f'{c.max_ops + 1} operations', f'{st}, {len(ops)} result{"s" if len(ops) != 1 else ""}')
        st, ops, out = c.send([word(PUTROOTFH)] * (c.max_ops - 1))
        show(f'{c.max_ops} operations', f'{st}, {len(ops)} results')
        st, ops, out = c.vread(dirfh, [fname(i).encode() for i in range(63)])
        show('63 files, 255 operations', f'{st}, {len(ops)} ops, {sum(len(x) for x in out["data"])} bytes')
        big = [word(PUTROOTFH), word(LOOKUP) + opaque(b'big.bin')] + [word(READ) + word(0) + b'\0' * 12 + hyper(0) + word(8192)] * 200
        try:
            st, ops, out = c.send(big)
            show('200 READs of 8 KiB from big.bin, 1.6 MiB', f'{st} at op {len(ops)}, {len(out["data"])} reads, {sum(len(x) for x in out["data"])} bytes')
        except EOFError:
            show('200 READs of 8 KiB from big.bin, 1.6 MiB', 'the connection closed'); c = Client('127.0.0.1').start()
        st, ops, out = c.send(big, cachethis=True)
        show('the same, cachethis', f'{st} at op {len(ops)}, {len(out["data"])} reads')
        st, ops, out = c.send(big[:2] + [big[2]] * 120)
        show('120 READs of 8 KiB from big.bin, 0.94 MiB', f'{st}, {len(out["data"])} reads')
        # Server Side Copy (RFC 7862 §15.2), the 4.2 half
        st, ops, out = c.vsscopy(dirfh, [b'f0010', b'f0011', b'f0012'])
        good = all(open(os.path.join(d, 'vread', f'f00{10+i}.c'), 'rb').read() == content(10 + i) for i in range(3))
        show('vsscopy three files, server-side COPY', f'{st}, copied {out.get("copied")}, bytes {"match" if good else "WRONG"}')
        st, ops, out = c.vcopy(dirfh, [b'f0013', b'f0014'])
        show('vcopy two files, through the client', f'{st}, wrote {out.get("written")}')
        st, ops, out = c.send([word(PUTFH) + opaque(dirfh), word(SEEK) + b'\0' * 16 + hyper(0) + word(1)])
        show('SEEK, a 4.2 op barge does not implement', f'{st} at op {len(ops)}')
        c.seqid += 1
        st, ops, _ = results(reply_body(rpc(c.sock, compound([seq(c.sid, c.seqid, 0), word(PUTFH) + opaque(dirfh), word(COPY) + b'\0' * 32 + hyper(0) + hyper(0) + hyper(0) + word(1) + word(1) + word(0)], minor=1))))
        show('COPY in a minor-version-1 compound', f'{st} at op {len(ops)}')
        st, _, o = c.send([word(PUTFH) + opaque(dirfh), c.opencreate(b'self.c')]); selfsid = o['stateids'][-1]
        st, ops, out = c.send([word(PUTFH) + opaque(dirfh), word(LOOKUP) + opaque(b'self.c'), word(SAVEFH), c.copy(c.ANON, selfsid)])
        show('COPY a file onto itself', f'{st} at op {len(ops)}')
        st, _, o = c.send([word(PUTFH) + opaque(dirfh), c.open(b'f0015')]); rosid = o['stateid']
        st, ops, out = c.send([word(PUTFH) + opaque(dirfh), word(LOOKUP) + opaque(b'f0000'), word(SAVEFH), word(PUTFH) + opaque(dirfh), word(LOOKUP) + opaque(b'f0015'), c.copy(c.ANON, rosid)])
        show('COPY to a destination opened read-only', f'{st} at op {len(ops)}')
        c.goodbye()
    finally:
        srv.terminate(); srv.wait()
