"""A seeded fuzzer for barge that knows the protocol: valid compounds from every builder of nfs4.py, with fields, bytes,
records and callbacks changed.

  BARGE=path python3 tests/wire/fuzz.py [--seed N] [--blocks N | --seconds S] [--block B] [--races] [--quiet]

A block is a fresh tree, a client with an open, a lock, a named attribute and (on Linux) a delegation, and 30 cases. The
seed and the block's number decide it, so --seed N --block B repeats a finding. After each case the process must live,
the request must have an answer and a second client must be served; after each block nothing beside the export may have
changed, and at the end memory and descriptors must be back near where they were. --races adds requests that run at once,
which no seed repeats. Exits 1 with one line for each distinct finding.
"""
import argparse, contextlib, ctypes, itertools, os, random, re, shutil, socket, struct, sys, threading, time
from pathlib import Path
import nfs4
from nfs4 import (ACCESS, ALLOCATE, ANON, ANSWERED, BIND_CONN_TO_SESSION, BYPASS, CLAIM_DELEGATE_CUR, CLAIM_DELEG_CUR_FH, CLAIM_NULL, CLONE, CLOSE,
                  COMMIT, COPY, CREATE, CREATE_SESSION, CURRENT, Client, Cred, DEALLOCATE, DELEGRETURN, DESTROY_CLIENTID, DESTROY_SESSION,
                  EXCHANGE_ID, FREE_STATEID, Ftype, GETFH, LINK, LOCK, LOCKT, LOCKU, LOOKUP, LOOKUPP, NVERIFY, NfsError, OPEN, OPENATTR,
                  OPEN_DOWNGRADE, Op, PUTFH, RAW, READ, READDIR, READLINK, READ_PLUS, REMOVE, RENAME, RESTOREFH, RpcError, SAVEFH, SECINFO, SEEK,
                  SEQUENCE, SETATTR, SHARE_BOTH, Server, Stateid, Status, TEST_STATEID, TO_EOF, UNCHECKED, VERIFY, WRITE, WRITE_LT, XdrError, bitmap,
                  enc, fattr, name, opaque, u32, u64)

linux = sys.platform == 'linux'
def near(*values): return [v + d for v in values for d in (-2, -1, 0, 1, 2)]
WORDS = [0, 1, 2, 3, 4, 5, 8, 63, 64, 65, 255, 256, 1024, 1025, 4095, 4096, 65535, 65536, *near(2**20, 2**31), 0x3ffffffe, 0x3fffffff, 2**32 - 2, 2**32 - 1]
HYPERS = [*WORDS, *near(2**32, 2**44, 2**62, 2**63), 2**64 - 65536, 2**64 - 2, 2**64 - 1]
NAMES = [b'', b'.', b'..', b'/', b'/etc', b'../outside', b'd/g', b'\0', b'f\0x', b'\xff\xfe', b'\xc3', b'e\xcc\x81', b'%s%n', b'a\nb', b'x' * 200,
         b'x' * 254, b'x' * 255, b'x' * 256, b'x' * 1024, b'x' * 4096, b'x' * 70000]
# barge may hang up for these: the record itself is broken, or the peer went. Any other reason leaves a request unanswered.
HANGUPS = 'EndOfStream RecordTooBig Truncated BadCall BadLength ReadFailed WriteFailed SendfileFailed'.split()
CRASH = 'panic: |Segmentation fault|Bus error'


class Changer:
    """Stands in for nfs4's encoders in one thread while it builds a request, and changes some of the fields."""
    def __init__(self, rng): self.rng, self.rate, self.thread, self.plain = rng, 0, threading.get_ident(), dict(nfs4._put)
    @contextlib.contextmanager
    def at(self, rate):
        self.rate = rate
        nfs4._put.update({c: (lambda v, c=c: self.put(c, v)) for c in self.plain})
        try: yield
        finally: nfs4._put.update(self.plain); self.rate = 0
    def put(self, code, value):
        change = getattr(self, code, None)
        if not change or threading.get_ident() != self.thread or self.rng.random() >= self.rate: return self.plain[code](value)
        return change(value)
    def w(self, v): return u32(self.rng.choice([*WORDS, max(v, 1) - 1, min(v + 1, 2**32 - 1)]))
    def h(self, v): return u64(self.rng.choice([*HYPERS, max(v, 1) - 1, min(v + 1, 2**64 - 1)]))
    b = w
    def o(self, v):
        r, whole = self.rng, opaque(v)
        return r.choice([lambda: opaque(r.choice(NAMES)), lambda: self.w(len(v)) + whole[4:], lambda: whole[:-1], lambda: whole + bytes(r.randrange(1, 5)),
                         lambda: opaque(v[:-1]), lambda: opaque(v + b'x')[:-1] + b'\xff', lambda: opaque(r.randbytes(len(v)))])()
    def n(self, v): return self.o(name(v))
    def f(self, v): return self.rng.choice([v[:-1], v[:len(v) // 2], v + bytes(4), v])
    v = i = f
    def s(self, v):
        r, v = self.rng, Stateid(int.from_bytes(v[:4]), v[4:]) if isinstance(v, bytes) else v
        word = r.choice([0, 4, 8])
        return self.plain['s'](r.choice([ANON, BYPASS, CURRENT, Stateid(2**32 - 1, bytes(12)), v._replace(seqid=r.choice(WORDS)),
            v._replace(other=v.other[:word] + u32(r.choice([*WORDS, 1023, 1087, 1088, 1343, 1344])) + v.other[word + 4:])]))
    def m(self, v):
        r = self.rng
        return r.choice([lambda: bitmap(r.sample(range(96), r.randrange(1, 40))), lambda: u32(4) + u32(2**32 - 1) * 4, lambda: u32(200) + r.randbytes(800),
                         lambda: self.w(3) + bitmap(v)[4:], lambda: u32(0), lambda: bitmap([200])])()
    def a(self, v):
        r, whole = self.rng, fattr(v)
        settable = ['size', 'mode', 'hidden', 'type', 'owner', 'owner_group', 'time_access_set', 'time_modify_set', 'fileid']
        return r.choice([lambda: self.m(v if isinstance(v, dict) else {}) + opaque(r.randbytes(r.choice([0, 4, 8, 64]))), lambda: whole + bytes(8), lambda: whole[:-4],
                         lambda: fattr({r.choice(settable): r.choice([u32(r.choice(WORDS)), u64(r.choice(HYPERS)), self.T(0),
                                                                      opaque(r.choice([*NAMES, b'4294967295', b'-1', b'+5', b'art@example.com']))])})])()
    def T(self, v): return u32(self.rng.choice([0, 1, 1, 1, 2])) + u64(self.rng.choice(HYPERS)) + u32(self.rng.choice(WORDS))
    def C(self, v): return b''.join(self.w(x) for x in v) + self.rng.choice([u32(0), u32(1) + self.w(0), u32(2), u32(2**32 - 1)])


class Rude(Client):
    """A client that answers callbacks with garbage."""
    def _callback(self, conn, record):
        class Kept:
            def send(self, answer): self.answer = answer
        kept, rng = Kept(), random.Random(len(self.callbacks))
        super()._callback(kept, record)
        good, at = kept.answer, 4 * rng.randrange(len(kept.answer) // 4)
        for answer in rng.choice([[good], [], [good, good], [good[:at + 1]], [good[:at] + u32(rng.choice(WORDS)) + good[at + 4:]], [good[:8] + rng.randbytes(40)]]):
            with contextlib.suppress(OSError): conn.send(answer)


def unlock(top):
    """Give the directories below top back their modes, so that they can be removed."""
    os.chmod(top, 0o755)
    for at, dirs, _ in os.walk(top):
        for d in dirs:
            if not os.path.islink(p := os.path.join(at, d)): os.chmod(p, 0o755)


class World:
    """What a block starts with: files, a client and its state."""
    def __init__(self, srv, rng):
        self.srv, self.rng, self.change, self.fuzzer, self.held, self.stale = srv, rng, Changer(rng), None, [], False
        root = srv.export
        unlock(root)
        for p in root.iterdir(): shutil.rmtree(p) if p.is_dir() and not p.is_symlink() else p.unlink()
        for d in ('d/sub', 'shut'): (root / d).mkdir(parents=True)
        for f, size in dict(f=10, g=5000, big=3 << 20).items(): (root / f).write_bytes(b'0123456789' * (size // 10))
        for i in range(30): (root / f'd/entry-{i}').touch()
        (root / 'd/g').write_bytes(b'delegated')
        (root / 'loop').symlink_to('loop')
        (root / 'out').symlink_to(srv.dir / 'outside/secret')
        (root / 'outdir').symlink_to(srv.dir / 'outside')
        self.odd = ['loop', 'out', 'outdir', 'shut']
        if linux:  # on a Mac even PUTFH opens it, and waits
            os.mkfifo(root / 'fifo')
            self.odd.append('fifo')
        if linux and os.getuid() == 0:
            os.mknod(root / 'null', 0o020666, os.makedev(1, 3))
            os.mknod(root / 'sock', 0o140666)
            self.odd += ['null', 'sock']
        (root / 'shut').chmod(0)
        self.mount()
    def mount(self):
        self.close()
        self.fuzzer = c = Rude(self.srv.port, 'fuzz', minor=self.rng.choice([1, 2, 2, 2]), verifier=self.rng.randbytes(8), timeout=self.srv.patience)
        c.mount()
        self.fh = {n: c.walk(n) for n in ['', 'd', *self.odd]} | {n: c.open(n, create=UNCHECKED).fh for n in ('g', 'big')}
        self.fh['gone'] = c.at(c.root, CREATE('gone'), GETFH()).ok().value
        c.at(c.root, REMOVE('gone')).ok()
        self.fh['forged'] = c.root[:-1] + bytes([c.root[-1] ^ 1])
        f, g = c.open('f', SHARE_BOTH, create=UNCHECKED), c.open('d/g', create=UNCHECKED)
        self.fh |= {'f': f.fh, 'd/g': g.fh}
        self.sids = [f.stateid, g.stateid, c.at(f.fh, LOCK(WRITE_LT, 0, 5, f.stateid, owner='lock')).ok().value]
        if g.delegation: self.sids.append(g.delegation.stateid)
        a = c.at(f.fh, OPENATTR(True), OPEN('attr', SHARE_BOTH, create=UNCHECKED), WRITE(b'value', CURRENT), GETFH()).ok()
        self.sids.append(a.get(Op.OPEN).stateid)
        self.fh |= {'attr': a.value, 'attrs': c.at(f.fh, OPENATTR(), GETFH()).ok().value}
    def close(self):
        for s in self.held: s.close()
        if self.fuzzer: self.fuzzer.disconnect()
        self.held, self.fuzzer = [], None
    def op(self, builder):
        """The operations of one valid call of this builder, most of the time on a file it suits."""
        r, c = self.rng, self.fuzzer
        def sid(): return r.choice([*self.sids, ANON, BYPASS, CURRENT])
        def file(): return r.choice(['f', 'g', 'new', 'attr', 'd'])
        def small(): return r.choice([0, 1, 5, 4096])
        def far(): return r.choice([0, 1, 5, 4096, 2**31, 2**32])
        def attrs(): return r.choice([{}, {'mode': 0o644}, {'size': 0}, {'mode': 0o600, 'time_modify_set': 10**18, 'time_access_set': None}, {'owner': str(os.getuid())}])
        def opening():
            claim = r.choice([CLAIM_NULL, CLAIM_NULL, *range(7)])
            return (file(), r.choice([1, 2, 3, 0x101, 0x401]), r.choice([0, 0, 0, 1, 2, 3])), dict(create=r.choice([None, 0, 1, 2, 3]), attrs=attrs(), claim=claim,
                delegation=sid() if claim in (CLAIM_DELEGATE_CUR, CLAIM_DELEG_CUR_FH) else 1)
        args = {ACCESS: lambda: (63,), ALLOCATE: lambda: (sid(), small(), 4096), BIND_CONN_TO_SESSION: lambda: (c.session, r.choice([1, 2, 3, 7])),
            CLONE: lambda: (sid(), sid(), 0, 0, 0), CLOSE: lambda: (sid(),), COMMIT: lambda: (far(), small()), COPY: lambda: (sid(), sid(), small(), far(), small()),
            CREATE: lambda: (file(), r.choice(list(Ftype)), attrs(), 'target', (1, 3)), CREATE_SESSION: lambda: (c.clientid, c.create_seqid),
            DEALLOCATE: lambda: (sid(), small(), 4096), DELEGRETURN: lambda: (sid(),), DESTROY_CLIENTID: lambda: (c.clientid,),
            DESTROY_SESSION: lambda: (c.session,), EXCHANGE_ID: lambda: (r.choice([b'fuzz', b'other']), r.choice([c.verifier, bytes(8)])),
            FREE_STATEID: lambda: (sid(),), LINK: lambda: (file(),), LOCK: lambda: (r.randrange(1, 5), small(), 10, sid(), r.choice([None, b'lock', b'o'])),
            LOCKT: lambda: (r.randrange(1, 5), small(), 10, 'o'), LOCKU: lambda: (small(), TO_EOF, sid()), LOOKUP: lambda: (file(),),
            NVERIFY: lambda: ({'size': 10},), VERIFY: lambda: ({'size': 10, 'type': 1},), OPENATTR: lambda: (True,), OPEN_DOWNGRADE: lambda: (sid(), 1),
            PUTFH: lambda: (r.choice(list(self.fh.values())),), READ: lambda: (sid(), small(), 4096), READDIR: lambda: (0, r.choice([('type',), ANSWERED])),
            READ_PLUS: lambda: (sid(), small(), 4096), REMOVE: lambda: (file(),), RENAME: lambda: (file(), file()), SECINFO: lambda: (file(),),
            SEEK: lambda: (sid(), small(), r.random() < .5), SEQUENCE: lambda: (c.session, 1), SETATTR: lambda: (attrs(), sid()), TEST_STATEID: lambda: self.sids,
            WRITE: lambda: (b'data' * small(), sid(), far(), r.randrange(3)),
            RAW: lambda: (r.choice([0, 1, 2, 35, 50, 60, 68, 72, 76, 10044, 2**32 - 1]), r.randbytes(16))}
        if builder is OPEN: at, how = opening(); op = OPEN(*at, **how)
        else: op = builder(*args.get(builder, tuple)())
        named = builder in (CREATE, LINK, LOOKUP, LOOKUPP, READDIR, REMOVE, RENAME, SECINFO, OPEN)
        where = r.choice(['', 'd', 'attrs'] if named else ['loop'] if builder is READLINK else ['f', 'f', 'f', 'd/g', 'attr'])
        if r.random() < .15: where = r.choice(list(self.fh))
        source = [PUTFH(self.fh[r.choice(['g', 'attr', 'attrs', 'd', ''])]), SAVEFH()] if builder in (COPY, CLONE, RENAME, LINK, RESTOREFH) else []
        return [*source, PUTFH(self.fh[where]), op]


BUILDERS = [f for n, f in vars(nfs4).items() if n.isupper() and callable(f)]
ALONE = [EXCHANGE_ID, CREATE_SESSION, DESTROY_SESSION, DESTROY_CLIENTID, BIND_CONN_TO_SESSION, SEQUENCE]

class Fuzzer:
    def __init__(self, seed=1, races=False, log=None, **settings):
        self.seed, self.races, self.log = seed, races, log or (lambda _: None)
        self.settings = dict(lease=3) | settings
        self.findings, self.cases, self.srv, self.block = {}, 0, None, 0
    def __enter__(self): return self
    def __exit__(self, *_): self.stop()

    # the server
    def start(self):
        self.srv = srv = Server(**self.settings).__enter__()
        began = time.monotonic()
        self.witness = srv.client('witness', timeout=20)
        srv.patience = self.witness.timeout = max(1.5, min(20, 60 * (time.monotonic() - began)))
        (srv.dir / 'outside/dir').mkdir(parents=True)
        (srv.dir / 'outside/secret').write_bytes(b'secret')
        (srv.dir / 'outside/secret').chmod(0o600)
        self.outside, self.base, self.used = self.fingerprint(), self.usage(), 0
    def stop(self):
        if not self.srv: return
        if self.srv.proc.poll() is None and self.used > 5: self.at_rest()
        self.srv.kill()
        unlock(self.srv.dir)
        self.srv.__exit__(None, None, None)
        self.srv = None
    def fingerprint(self):
        """Everything beside the export but the state directory, whose files come and go."""
        out = {}
        for p in [self.srv.dir, self.srv.dir / 'outside', *(self.srv.dir / 'outside').rglob('*'), self.srv.state / 'barge.key']:
            st = p.lstat()
            out[str(p)] = st.st_mode, st.st_uid, st.st_mtime_ns, st.st_ctime_ns, '' if not st.st_mode & 0o400 else p.read_bytes() if p.is_file() else sorted(os.listdir(p))
        return out
    def usage(self):
        """Resident KiB and descriptors of barge."""
        pid = self.srv.proc.pid
        if linux: return int(re.search(r'VmRSS:\s+(\d+)', Path(f'/proc/{pid}/status').read_text())[1]), len(os.listdir(f'/proc/{pid}/fd'))
        # libproc reports the child's resident bytes and open descriptors
        # directly. A failed query must never be counted as zero descriptors.
        info = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True).proc_pidinfo
        def query(flavor, size):
            buf = ctypes.create_string_buffer(size)
            n = info(pid, flavor, 0, buf, size)
            if n <= 0: raise OSError(ctypes.get_errno(), 'proc_pidinfo')
            return buf.raw[:n]
        # proc_taskinfo starts with uint64_t virtual_size, resident_size.
        rss = struct.unpack_from('=Q', query(4, 96), 8)[0] // 1024  # PROC_PIDTASKINFO
        size = 4096
        while len(fds := query(1, size)) == size: size *= 2  # PROC_PIDLISTFDS
        return rss, len(fds) // 8  # proc_fdinfo has two 32-bit fields
    def at_rest(self):
        """With every connection closed, barge is back near where it began."""
        self.witness.disconnect()
        end = time.monotonic() + self.srv.patience + 5
        while (now := self.usage())[1] > self.base[1] + 8 and time.monotonic() < end: time.sleep(.1)
        if now[1] > self.base[1] + 8: self.found(f'descriptors left open: {self.base[1]} at first, {now[1]} after every client left')
        if now[0] > self.base[0] + 150_000: self.found(f'resident memory grew from {self.base[0]} to {now[0]} KiB')

    # findings
    def found(self, what):
        if what in self.findings: return
        self.findings[what] = f'{what}\n    --seed {self.seed} --block {self.block}, case {self.case}: {self.what}'
        self.log(self.findings[what])
    def dead(self, patience=0.0):
        """The signature of a crash, once barge has printed it and gone; None while it lives."""
        end = time.monotonic() + patience
        while self.srv.proc.poll() is None:
            if time.monotonic() > end and not (re.search(CRASH, self.srv.log[self.seen:]) and time.monotonic() < end + 30): return None
            time.sleep(.02)
        lines = self.srv.log.splitlines()
        at = next((i for i, line in enumerate(lines) if re.search(CRASH, line)), None)
        if at is None: return f'exit {self.srv.proc.returncode}: {lines[-1:]}'
        inside = (re.search(r' in (\w+?)(?:__\w+_\d+)? \(', line) for line in lines[at:] if '/std/' not in line)
        where = next((m[1] for m in inside if m and m[1] != 'log'), '?')
        return f'crash: {re.sub("^.*?(?=panic|Segm|Bus)", "", lines[at])} in {where}'
    def alive(self, answered):
        """barge lives and serves another client promptly. False when this server is of no more use."""
        crash = self.dead(0 if answered else .3)
        if crash: self.found(crash); return False
        try: self.witness.getattr(self.witness.root, 'type')
        except NfsError: pass  # served, if only to say that a case took the root's mode away
        except Exception as e:
            self.found(self.dead(1) or f'another client is not served ({type(e).__name__})')
            return False
        said = self.srv.log[self.seen:]
        self.seen += len(said)
        for reason in re.findall(r'connection error: (\w+)', said):
            if reason not in HANGUPS: self.found(f'hung up instead of an answer: {reason}')
        return True

    # cases: each sends something, says whether barge answered as it must, and describes itself in .what
    def compound(self, w):
        """Operations with changed fields, behind a SEQUENCE or, as one that needs none, first."""
        r, how, alone = w.rng, {}, w.rng.random() < .1
        builders = [r.choice(ALONE), *r.choices(BUILDERS, k=r.randrange(3))] if alone else r.choices(BUILDERS, k=r.choice([1, 1, 2, 3, 6]))
        with w.change.at(r.choice([0, .05, .2, .2, .5])):
            ops = [op for i, b in enumerate(builders) for op in (w.op(b)[-1:] if alone and i == 0 else w.op(b))]
        if r.random() < .1: how['count'] = r.choice(WORDS)
        if r.random() < .05: how['tag'] = r.choice(NAMES)
        if r.random() < .05: how['minor'] = r.choice(WORDS)
        if r.random() < .2: how['cachethis'] = True
        if r.random() < .1 and sum(map(len, ops)) < 5000: how['fragment'] = r.choice([1, 3, 4, 1000])
        self.what = f'{" ".join(b.__name__ for b in builders)} {str(how)[:90]} [{b"".join(ops).hex()[:400]}]'
        return self.answer(w, w.fuzzer.start(ops, slot=None if alone else 0, **how))
    def corrupt(self, w):
        """A valid compound cut short, or with a word or its end changed."""
        r, c = w.rng, w.fuzzer
        ops = [SEQUENCE(c.session, c.seqids[0] + 1), *(op for b in r.choices(BUILDERS, k=2) for op in w.op(b))]
        args = enc('oww', b'', c.minor, len(ops)) + b''.join(ops)
        at = 4 * r.randrange(len(args) // 4)
        args = r.choice([lambda: args[:r.randrange(len(args))], lambda: args[:at] + u32(r.choice(WORDS)) + args[at + 4:], lambda: args[:at] + args[at + 4:],
                         lambda: args[:at] + u32(r.choice(WORDS)) + args[at:], lambda: args + r.randbytes(r.choice([1, 4, 5000]))])()
        self.what = f'corrupt [{args.hex()[:400]}]'
        return self.answer(w, c.rpc(args, slot=0, seqid=c.seqids[0] + 1))
    def answer(self, w, call):
        w.stale = True
        try:
            reply = w.fuzzer.finish(call, self.srv.patience)
            if strange := [x for x in reply if not isinstance(x.status, Status)]: self.found(f'unknown status {strange[0]}')
            lost = Status.BADSESSION, Status.SEQ_MISORDERED, Status.SEQ_FALSE_RETRY, Status.STALE_CLIENTID
            w.stale = any(x.op in (Op.EXCHANGE_ID, Op.CREATE_SESSION, Op.DESTROY_SESSION, Op.SEQUENCE) or x.status in lost for x in reply) or w.rng.random() < .02
        except RpcError as e:
            if 'GARBAGE' not in str(e): self.found(f'{e} for a valid call')
            w.stale = False
        except XdrError as e: self.found(f'malformed reply: {e}')
        except TimeoutError:
            if not self.dead(.3): self.found(' '.join(['no answer', *(f'on {n}' for n in w.odd if w.fh[n] in call.record)]))
            return False
        except OSError: return False
        return True
    def record(self, w):
        """What comes under the COMPOUND: record marks, fragments, the RPC header, credentials, connections that stop."""
        r, c = w.rng, w.fuzzer
        args = enc('oww', b'', 2, 1) + DESTROY_SESSION(bytes(16))
        words = [r.getrandbits(32), 0, 2, 100003, 4, 1]
        kind = r.choice(['split', 'split', 'mark', 'half', 'header', 'credential', 'reply', 'deaf', 'reset', 'short'])
        if kind == 'header': words[r.randrange(2, 6)] = r.choice([*WORDS, 3, 4, 100003])
        cred = enc('wowo', 1, nfs4._authsys(Cred(1, 2, tuple(range(r.choice([0, 16, 17, 1000]))))), 0, b'')
        if kind == 'credential':
            cred = r.choice([lambda: enc('wowo', r.choice(WORDS), r.randbytes(r.choice([0, 4, 400, 401, 5000])), 0, b''), lambda: u32(1) + u32(r.choice(WORDS)) + cred[8:],
                             lambda: cred[:-8] + u32(r.choice(WORDS)) + u32(r.choice(WORDS)), lambda: enc('wowo', 1, u32(0) + u32(r.choice(WORDS)) + bytes(12), 0, b'')])()
        if kind == 'reply': words, args = [r.getrandbits(32), 1, *r.choices([0, 1, 2, *WORDS], k=r.randrange(12))], r.randbytes(r.choice([0, 1, 40]))
        body = b''.join(map(u32, words)) + (b'' if kind == 'reply' else cred) + args
        if kind == 'short': body = body[:r.randrange(40)]
        self.what = f'record {kind} [{body.hex()[:300]}]'
        s, keep = socket.create_connection(c.address, self.srv.patience), False
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        try:
            if kind == 'split':
                cuts = sorted(r.choices(range(len(body) + 1), k=r.choice([1, 2, 5, 40])))  # equal cuts make empty fragments
                parts = [body[a:b] for a, b in zip([0, *cuts], [*cuts, len(body)])]
                for i, p in enumerate(parts): s.sendall(u32(len(p) | (i == len(parts) - 1) << 31) + p)
            elif kind == 'mark': s.sendall(u32(r.choice([*WORDS, 2**31 + 2**20 + 4096, 2**31 + 2**20 + 4097])) + body)
            elif kind == 'half':
                s.sendall((u32(len(body) | 1 << 31) + body)[:r.randrange(1, len(body))])
                keep = len(w.held) < 3 and r.random() < .5  # left open as long as this client lives
            elif kind in ('deaf', 'reset'):
                w.stale = True  # slots 1 and 2 are anyone's guess after this
                for i in range(1, 3):
                    one = b''.join(map(u32, [i, 0, 2, 100003, 4, 1, 0, 0, 0, 0])) + enc('oww', b'', c.minor, 3)
                    one += SEQUENCE(c.session, c.seqids[i] + 1, i) + PUTFH(w.fh['big']) + READ(ANON, 0, 1 << 20)
                    s.sendall(u32(len(one) | 1 << 31) + one)
                s.recv(1)
                if kind == 'reset': s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
            else: s.sendall(u32(len(body) | 1 << 31) + body)
            if kind in ('split', 'header', 'credential'):
                try: got = s.recv(65536)
                except TimeoutError: self.found(f'no answer to a record: {kind}'); return False
                if kind == 'split' and got[24:28] != u32(0): self.found('a record in fragments is not served')
            elif not keep: s.shutdown(socket.SHUT_WR)
        except OSError: pass  # barge may hang up while this still sends
        finally:
            if keep: w.held.append(s)
            else: s.close()
        return True
    def race(self, w):
        """Changed compounds on six slots at once, while the session or the file under them may go."""
        r, c, self.what = w.rng, w.fuzzer, 'race'
        with w.change.at(.1): batch = [[op for b in r.choices(BUILDERS, k=20) for op in w.op(b)] for _ in range(6)]
        other, fine = c.connect(), False
        with contextlib.suppress(OSError):
            calls = [c.start(ops, slot=i) for i, ops in enumerate(batch, 1)]
            if r.random() < .5: calls.append(c.start([DESTROY_SESSION(c.session)], slot=None, conn=other))
            else: (self.srv.export / 'f').unlink(missing_ok=True)
            fine = all([self.answer(w, call) for call in calls])
        w.stale = True
        return fine

    def run_block(self, block):
        self.block, self.case, self.what = block, 0, 'setup'
        if not self.srv: self.start()
        rng, self.seen, w = random.Random(f'{self.seed}/{block}'), len(self.srv.log), None
        kinds = [self.compound] * 14 + [self.corrupt] * 3 + [self.record] * 3 + [self.race] * (2 * self.races)
        try:
            w = World(self.srv, rng)
            for self.case in range(1, 31):
                if linux and self.case % 10 == 0:
                    with contextlib.suppress(OSError): os.utime(self.srv.export / 'd/g')  # a recall
                self.cases += 1
                if not self.alive(rng.choice(kinds)(w)): self.stop(); break
                if w.stale: w.mount(); w.stale = False
            self.used += 1
            try: now = self.srv and self.fingerprint()
            except PermissionError as e: now = {e.filename: 'unreadable'}
            if now and now != self.outside:
                self.found('changed outside the export: ' + ', '.join(Path(p).name for p in now | self.outside if now.get(p) != self.outside.get(p)))
                self.stop()
        except NfsError: pass  # the client's setup lost its files to a case, such as a RENAME of d
        except (OSError, RpcError) as e:
            self.found(self.dead(.3) or f'the setup of a client failed: {e!r}')
            self.stop()
        finally:
            if w: w.close()
    def run(self, blocks=None, seconds=None, first=0):
        """Run blocks until so many are done or so many seconds are over. Returns the findings."""
        end = time.monotonic() + seconds if seconds else None
        for b in itertools.count(first):
            if b - first == blocks or end and time.monotonic() > end: break
            self.run_block(b)
        self.stop()
        return list(self.findings.values())


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--seed', type=int, default=1)
    p.add_argument('--blocks', type=int)
    p.add_argument('--seconds', type=float)
    p.add_argument('--block', type=int)
    p.add_argument('--races', action='store_true')
    p.add_argument('--quiet', action='store_true', help='LOG 0, as on the NAS')
    a = p.parse_args()
    with Fuzzer(a.seed, a.races, lambda line: print(line, flush=True), verbose=int(not a.quiet)) as f:
        began = time.monotonic()
        if a.block is None: f.run(a.blocks or (None if a.seconds else 100), a.seconds)
        else: f.run(1, first=a.block)
        print(f'{f.block + 1} blocks, {f.cases} cases, {len(f.findings)} finding(s) in {time.monotonic() - began:.1f} s')
    sys.exit(bool(f.findings))


if __name__ == '__main__': main()
