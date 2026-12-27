"""Client state, locking, restarts and delegations over the wire: docs/qa/scenarios.md, CS, LK, RR and DEL."""
import contextlib, fcntl, hashlib, os, re, resource, shutil, socket, stat, subprocess, sys, tempfile, time, unittest
from concurrent.futures import ThreadPoolExecutor
from unittest import mock
from nfs4 import (CREATE, ALLOCATE, ANON, BYPASS, CLAIM_DELEGATE_CUR, CLAIM_DELEGATE_PREV, CLAIM_DELEG_CUR_FH, CLAIM_DELEG_PREV_FH,
                  CLAIM_PREVIOUS, CLONE, CLOSE, COMMIT, COPY, CREATE_SESSION, CURRENT, CbReply, Channel, DEALLOCATE,
                  DELEGRETURN, DENY_BOTH, DENY_NONE, DENY_READ, DENY_WRITE, DESTROY_CLIENTID, DESTROY_SESSION, EXCHANGE_ID,
                  FREE_STATEID, GETATTR, LINK, LOCK, LOCKT, LOCKU, LOOKUP, OPEN, OPENATTR, OPEN_DOWNGRADE, PUTFH, PUTROOTFH, READ,
                  READW_LT, READ_LT, READ_PLUS, RECLAIM_COMPLETE, REMOVE, RENAME, SAVEFH, SEEK, SETATTR, SHARE_BOTH,
                  SHARE_READ, SHARE_WRITE, SeqFlag, Server, Status, TEST_STATEID, TO_EOF, UNCHECKED, WRITE, WRITEW_LT, WRITE_LT)

linux = sys.platform == 'linux'
guest = linux and socket.gethostname() == 'barge-vm' and os.geteuid() == 0  # tools/vm: the clock may be moved


def until(check, timeout, what='the condition'):
    """The first true value of check(), asked every 20 ms."""
    end = time.monotonic() + timeout
    while not (value := check()):
        if time.monotonic() > end: raise AssertionError(f'{what}: not within {timeout} s')
        time.sleep(0.02)
    return value

def put(srv, *names, data=b'data'):
    for n in names: (srv.export / n).write_bytes(data)

def held(c, name, **how):
    """A read open of the file, with the delegation it must bring."""
    f = c.open(name, **how)
    assert f.delegation, f'no delegation on {name}'
    return f

def alive(c):
    """A SEQUENCE, which renews the lease."""
    return c.call([]).ok() is not None

def give_back(c, f): return c.at(f.fh, DELEGRETURN(f.delegation.stateid)).ok()
def test(c, *stateids): return c.call([TEST_STATEID(*stateids)]).ok().value

@contextlib.contextmanager
def strace(srv, *options):
    """strace of every thread of the server, from here to the end of the block."""
    p = subprocess.Popen(['strace', '-q', '-f', '-p', str(srv.proc.pid), *options], stderr=subprocess.DEVNULL)
    tasks = f'/proc/{srv.proc.pid}/task'
    def traced(t):
        with open(f'{tasks}/{t}/status') as f: return 'TracerPid:\t0\n' not in f.read()
    try:
        until(lambda: all(map(traced, os.listdir(tasks))), 10, 'strace attached')
        yield
    finally:
        p.terminate()
        p.wait(10)


class ClientState(unittest.TestCase):
    def test_slots(self):
        """CS-01: the client's request, capped by the server's limit."""
        for limit, asked, granted in ((64, 1, 1), (64, 64, 64), (64, 65, 64), (4, 64, 4)):
            with self.subTest(limit=limit, asked=asked), Server(slots=limit) as srv:
                c = srv.client(mount=False).mount(fore=Channel(slots=asked))
                self.assertEqual(c.call([], slot=granted - 1).ok().sequence.highest, granted - 1)
                self.assertEqual(c.call([], slot=granted).status, Status.BADSLOT)

    def test_reply_cache_limit(self):
        """CS-04: a cachethis reply of 4096 bytes is kept, one of 4100 is refused, and the refusal is kept."""
        with Server() as srv:
            put(srv, 'f', data=bytes(8192))
            c = srv.client()
            fh = c.walk('f')
            around = len(c.at(fh, READ(count=4), cachethis=True).ok().raw) - 4
            for size, status in ((4096, Status.OK), (4100, Status.REP_TOO_BIG_TO_CACHE)):
                r = c.at(fh, READ(count=size - around), cachethis=True)
                self.assertEqual(r.status, status, size)
                if status == Status.OK: self.assertEqual(len(r.raw), size)
                put(srv, 'f', data=b'new' * 4096)
                self.assertEqual(c.resend().raw, r.raw)

    def test_small_reply_cache(self):
        with Server() as srv:
            put(srv, 'f', data=bytes(1024))
            c = srv.client(mount=False).mount(fore=Channel(cached=96))
            fh = c.walk('f')
            for target, op in ((c.root, OPEN('oversized', create=UNCHECKED)), (fh, READ(count=512))):
                r = c.at(target, op, cachethis=True)
                self.assertEqual(r.status, Status.REP_TOO_BIG_TO_CACHE)
                self.assertEqual(c.resend().raw, r.raw)
                self.assertFalse((srv.export / 'oversized').exists())
            self.assertEqual(len(c.at(fh, READ(count=16), cachethis=True).ok().raw), 96)
            self.assertEqual(len(c.at(fh, READ(count=512)).ok().value.data), 512)

    def test_retry_with_another_highest_slot(self):
        """CS-26: Linux builds the SEQUENCE of a resend anew, with the highest slot it uses by then; the rest is the retry's proof."""
        with Server() as srv:
            c = srv.client()
            first = c.at(c.root, CREATE('d'), cachethis=True, highest=0).ok()
            again = c.reconnect().at(c.root, CREATE('d'), cachethis=True, highest=5, seqid=c.seqids[0])
            self.assertEqual(again.raw, first.raw)
            self.assertEqual(c.at(c.root, CREATE('e'), cachethis=True, highest=0, seqid=c.seqids[0]).status, Status.SEQ_FALSE_RETRY)

    def test_create_session_replay(self):
        """CS-07: beside the live session, whose slots stay as they were, and after DESTROY_SESSION."""
        with Server() as srv:
            c = srv.client(mount=False)
            c.exchange_id()
            c.create_session()
            create, session, following = c.last, c.session, c.create_seqid
            cached = c.call([PUTROOTFH()], cachethis=True).ok()
            again = c.resend(create)
            self.assertEqual(again.ok().value.session, session)
            c.last = None
            retry = c.call([PUTROOTFH()], seqid=c.seqids[0], cachethis=True)
            self.assertEqual(retry.raw, cached.raw)
            c.call([PUTROOTFH()]).ok()
            for seqid in following + 1, following - 2:
                self.assertEqual(c.compound([CREATE_SESSION(c.clientid, seqid)]).status, Status.SEQ_MISORDERED, seqid)
            c.compound([DESTROY_SESSION(session)]).ok()
            self.assertEqual(c.resend(create).raw, again.raw)

    def test_64_owners(self):
        """CS-08: a 65th owner is refused, a known one served, and all 64 sessions still answer."""
        with Server(workers=1) as srv:
            clients = [srv.client(f'owner {i}', complete=False) for i in range(64)]
            late = srv.client('one more', mount=False)
            self.assertEqual(late.compound([EXCHANGE_ID(late.owner, late.verifier)]).status, Status.RESOURCE)
            known = clients[7]
            self.assertEqual(known.compound([EXCHANGE_ID(known.owner, known.verifier)]).ok().value.clientid, known.clientid)
            self.assertEqual({c.call([PUTROOTFH()]).status for c in clients}, {Status.OK})

    def test_courtesy_gives_way(self):
        """CS-14: another client's LOCK, LOCKT and OPEN against what a live holder, then a courtesy one, holds."""
        with Server(lease=1) as srv:
            put(srv, 'lock', 'lockt', 'open')
            b, holders = srv.client('b'), {}
            fb = b.open('lock', SHARE_BOTH)
            for n in 'lock', 'lockt', 'open':
                h = holders[n] = srv.client(n)
                f = h.open(n, SHARE_BOTH, DENY_READ if n == 'open' else DENY_NONE)
                if n != 'open': h.at(f.fh, LOCK(WRITE_LT, 0, 10, f.stateid, owner='h')).ok()
            asks = {'lock': lambda: b.at(fb.fh, LOCK(WRITE_LT, 5, 1, fb.stateid, owner='b')),
                    'lockt': lambda: b.at(b.walk('lockt'), LOCKT(READ_LT, 5, 1, 'b')),
                    'open': lambda: b.at(b.root, OPEN('open'))}
            for n, status in ('lock', Status.DENIED), ('lockt', Status.DENIED), ('open', Status.SHARE_DENIED):
                holders[n].call([]).ok()
                self.assertEqual(asks[n]().status, status, n)
            until(lambda: alive(b) and srv.log.count('idle: courtesy') >= 3, 5, 'three courtesy clients')
            for n in asks:
                with self.subTest(n):
                    self.assertEqual(asks[n]().status, Status.OK)
                    self.assertEqual(holders[n].call([]).status, Status.BADSESSION)

    @unittest.skipUnless(linux, 'delegations need Linux leases')
    def test_deny_read_against_a_delegation(self):
        """CS-16: B's OPEN denying reads recalls A's delegation, and is granted once A returns it or a lease has passed."""
        with Server(lease=1) as srv:
            put(srv, 'live', 'courtesy')
            b, live, asleep = srv.client('b'), srv.client('live'), srv.client('courtesy')
            fs = {n: held(c, n) for n, c in (('live', live), ('courtesy', asleep))}
            for n, c in ('live', live), ('courtesy', asleep): c.close(fs[n])
            until(lambda: alive(b) and alive(live) and 'idle: courtesy' in srv.log, 5, 'a courtesy client')
            last, end = {}, time.monotonic() + 3  # a lease, a sweep, and one second more
            while time.monotonic() < end and set(last.values()) != {Status.OK}:
                for n in 'live', 'courtesy':
                    if last.get(n) != Status.OK: last[n] = b.at(b.root, OPEN(n, SHARE_READ, DENY_READ, owner=n)).status
                live.call([]).ok()
                if live.callbacks and 'live' in fs: give_back(live, fs.pop('live'))
                time.sleep(0.05)
            for n, c in ('live', live), ('courtesy', asleep):
                with self.subTest(n): self.assertEqual((last[n], len(c.callbacks)), (Status.OK, 1), '(status, recalls)')

    def test_upgrade(self):
        """CS-18: READ then WRITE by one owner is one open; another owner's and another file's are their own."""
        with Server() as srv:
            put(srv, 'f', 'g')
            c = srv.client()
            first, both = c.open('f', SHARE_READ, owner='o'), c.open('f', SHARE_WRITE, owner='o')
            self.assertEqual((first.stateid.seqid, both.stateid), (1, (2, first.stateid.other)))
            c.write(both, b'new')
            self.assertEqual(c.read(both), b'newa')
            others = c.open('f', owner='p'), c.open('g', owner='o')
            self.assertEqual(len({f.stateid.other for f in (both, *others)}), 3)
            c.close(both)
            for op in READ(both.stateid), WRITE(b'x', both.stateid), CLOSE(both.stateid):
                self.assertEqual(c.at(both.fh, op).status, Status.BAD_STATEID)
            for f in others: c.read(f); c.close(f)

    def test_destroy_clientid(self):
        """CS-19: busy with only an open or only a delegation left."""
        with Server() as srv:
            put(srv, 'f')
            for what in 'open', *(['delegation'] if linux else []):
                with self.subTest(what):
                    c = srv.client(what)
                    f = c.open('f', SHARE_BOTH if what == 'open' else SHARE_READ)
                    if what == 'delegation': c.close(f)
                    c.compound([DESTROY_SESSION(c.session)]).ok()
                    self.assertEqual(c.compound([DESTROY_CLIENTID(c.clientid)]).status, Status.CLIENTID_BUSY)
                    c.create_session()
                    if what == 'open': c.close(f)
                    else: give_back(c, f)
                    c.unmount()

    def test_1024_opens(self):
        """CS-20: from a soft descriptor limit of 1024."""
        names = [f'{i:04}' for i in range(1024)]
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        resource.setrlimit(resource.RLIMIT_NOFILE, (1024, hard))
        with contextlib.ExitStack() as stack:
            try: srv = stack.enter_context(Server())
            finally: resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard))
            put(srv, *names, 'more')
            c = srv.client()
            batches = [names[i:i + 64] for i in range(0, 1024, 64)]
            opened = [r.value for b in batches for r in c.call([op for n in b for op in (PUTROOTFH(), OPEN(n))]).ok()[1::2]]
            self.assertEqual(len({f.stateid.other for f in opened}), 1024)
            self.assertEqual(c.at(c.root, OPEN('more')).status, Status.RESOURCE)
            sids = dict(zip(names, (f.stateid for f in opened)))
            data = [r.value.data for b in batches for r in c.call([op for n in b for op in
                    (PUTROOTFH(), LOOKUP(n), READ(sids[n], count=4))]).ok()[2::3]]
            self.assertEqual(data, [b'data'] * 1024)
            c.at(c.walk(names[0]), CLOSE(sids[names[0]])).ok()
            c.open('more')

    @unittest.skipUnless(guest, 'all_squash needs root; an unlinked file stays reachable only on Linux')
    def test_unlinked_while_open(self):
        """CS-22: every way to use an unlinked file that is open, by a squashed client, or only delegated."""
        with Server(squash='1000:1000') as srv:
            os.chown(srv.export, 1000, 1000)
            c, other = srv.client('c'), srv.client('other')
            f = c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o600})
            g = other.open('f')
            lock = c.at(f.fh, LOCK(WRITE_LT, 0, 4, f.stateid, owner='l')).ok().value
            os.unlink(srv.export / 'f')
            for op in (WRITE(b'data', f.stateid), SETATTR({'size': 2}, f.stateid), SETATTR({'mode': 0o640}, f.stateid), LOCKU(0, 4, lock)):
                self.assertEqual(c.at(f.fh, op).status, Status.OK)
            f.stateid = c.at(f.fh, OPEN_DOWNGRADE(f.stateid, SHARE_READ)).ok().value
            other.close(g)
            self.assertEqual((c.read(f), c.getattr(f.fh, 'numlinks', 'mode')), (b'da', {'numlinks': 0, 'mode': 0o640}))
            c.close(f)
            self.assertEqual(c.at(f.fh).status, Status.STALE)

            (srv.export / 'd').write_bytes(b'data')
            d = held(c, 'd')
            c.close(d)
            os.unlink(srv.export / 'd')
            self.assertEqual(c.at(d.fh, READ(d.delegation.stateid)).ok().value.data, b'data')
            give_back(c, d)
            self.assertEqual(c.at(d.fh).status, Status.STALE)


class Locking(unittest.TestCase):
    def test_ranges(self):
        """LK-01: what conflicts, what a refusal says, the edges of a range, and what LOCKU and a relock free."""
        with Server() as srv:
            put(srv, 'f')
            a, b = srv.client('a'), srv.client('b')
            fa, fb = a.open('f', SHARE_BOTH), b.open('f', SHARE_BOTH)
            def take(type, offset, length): return a.at(fa.fh, LOCK(type, offset, length, fa.stateid, owner='la')).ok().value
            def ask(type, offset, length):
                """LOCKT, then LOCK, which is undone; both must agree."""
                tested, got = b.at(fb.fh, LOCKT(type, offset, length, 'lb')), b.at(fb.fh, LOCK(type, offset, length, fb.stateid, owner='lb'))
                self.assertEqual(tested.status, got.status)
                if got.status == Status.DENIED: self.assertEqual(vars(tested.value), vars(got.value)); return got.value
                b.at(fb.fh, LOCKU(offset, length, got.ok().value)).ok()

            for mine in READ_LT, WRITE_LT:
                sid = take(mine, 10, 10)
                for theirs in READ_LT, WRITE_LT, READW_LT, WRITEW_LT:
                    for offset, length in (0, 10), (20, 1), (20, TO_EOF): self.assertIsNone(ask(theirs, offset, length))
                    for offset, length in (0, 11), (19, 1), (0, TO_EOF):
                        denied = ask(theirs, offset, length)
                        if mine == READ_LT and theirs in (READ_LT, READW_LT): self.assertIsNone(denied)
                        else: self.assertEqual(vars(denied), dict(offset=10, length=10, type=mine, clientid=a.clientid, owner='la'))
                a.at(fa.fh, LOCKU(0, TO_EOF, sid)).ok()

            for offset, length in (0, 0), (2**64 - 10, 20), (1, 2**64 - 2):
                expected = Status.OK if length == 2**64 - 2 else Status.INVAL
                for op in LOCKT(READ_LT, offset, length, 'lb'), LOCK(READ_LT, offset, length, fb.stateid, owner='lb'):
                    self.assertEqual(b.at(fb.fh, op).status, expected, (offset, length))
            b.at(fb.fh, CLOSE(fb.stateid))
            b.at(fb.fh, LOCKU(0, TO_EOF, b.at(fb.fh, LOCK(READ_LT, 0, 1, fb.stateid, owner='lb')).ok().value)).ok()

            sid = take(WRITE_LT, 100, TO_EOF)
            self.assertEqual((ask(READ_LT, 2**63, 1).offset, ask(READ_LT, 2**64 - 2, 1).length), (100, TO_EOF))
            sid = a.at(fa.fh, LOCKU(200, 100, sid)).ok().value  # [100, 200) and [300, end) are left
            self.assertIsNone(ask(WRITE_LT, 200, 100))
            self.assertEqual((ask(READ_LT, 199, 2).offset, ask(READ_LT, 299, 2).offset), (100, 300))
            take(READ_LT, 120, 20)
            self.assertIsNone(ask(READ_LT, 120, 20))
            self.assertEqual([ask(READ_LT, o, 1) is None for o in (119, 140)] + [ask(WRITE_LT, 120, 1).type], [False, False, READ_LT])

    def test_downgrade(self):
        """LK-04: access and deny bits given up are free to others; bits the open does not have are INVAL."""
        with Server() as srv:
            put(srv, 'f')
            a, b = srv.client('a'), srv.client('b')
            f = a.open('f', SHARE_BOTH, DENY_WRITE)
            self.assertEqual(b.at(b.root, OPEN('f', SHARE_WRITE)).status, Status.SHARE_DENIED)
            self.assertEqual(a.at(f.fh, OPEN_DOWNGRADE(f.stateid, SHARE_READ, DENY_BOTH)).status, Status.INVAL)
            down = a.at(f.fh, OPEN_DOWNGRADE(f.stateid, SHARE_READ)).ok().value
            self.assertEqual(down, (f.stateid.seqid + 1, f.stateid.other))
            self.assertEqual(a.at(f.fh, WRITE(b'x', down)).status, Status.OPENMODE)
            b.open('f', SHARE_WRITE)
            for access, deny in (SHARE_WRITE, DENY_NONE), (SHARE_BOTH, DENY_NONE), (SHARE_READ, DENY_WRITE), (0, DENY_NONE):
                self.assertEqual(a.at(f.fh, OPEN_DOWNGRADE(down, access, deny)).status, Status.INVAL, (access, deny))
            self.assertEqual(a.at(f.fh, READ(down)).ok().value.data, b'data')

    def test_io_by_lock_stateid(self):
        """LK-08: READ, WRITE and each side of COPY; the mode is that of the open the lock was made under."""
        with Server() as srv:
            put(srv, 'f', 'g', 'ro')
            c = srv.client()
            fs = {n: c.open(n, SHARE_READ if n == 'ro' else SHARE_BOTH) for n in ('f', 'g', 'ro')}
            lock = {n: c.at(f.fh, LOCK(READ_LT, 0, 4, f.stateid, owner='l')).ok().value for n, f in fs.items()}
            def copy(source, target):
                return c.call([PUTFH(fs[source].fh), SAVEFH(), PUTFH(fs[target].fh), COPY(lock[source], lock[target], 0, 4, 4)]).status
            c.at(fs['f'].fh, WRITE(b'DATA', lock['f'])).ok()
            self.assertEqual(c.at(fs['f'].fh, READ(lock['f'])).ok().value.data, b'DATA')
            self.assertEqual([copy('f', 'g'), copy('ro', 'f')], [Status.OK] * 2)
            self.assertEqual([(srv.export / n).read_bytes() for n in 'fg'], [b'DATAdata', b'dataDATA'])
            self.assertEqual([copy('f', 'ro'), c.at(fs['ro'].fh, WRITE(b'x', lock['ro'])).status], [Status.OPENMODE] * 2)
            self.assertEqual(c.at(fs['ro'].fh, READ(lock['ro'])).ok().value.data, b'data')

    def test_only_between_clients(self):
        """LK-10: a server process's lock and a client's do not see each other; a blocking LOCK is answered at once."""
        with Server() as srv:
            put(srv, 'nfs', 'local')
            a, b = srv.client('a'), srv.client('b')
            f, g = a.open('nfs', SHARE_BOTH), a.open('local', SHARE_BOTH)
            a.at(f.fh, LOCK(WRITE_LT, 0, TO_EOF, f.stateid, owner='l')).ok()
            with open(srv.export / 'nfs', 'r+') as one, open(srv.export / 'local', 'r+') as two:
                for local in one, two: fcntl.lockf(local, fcntl.LOCK_EX | fcntl.LOCK_NB)
                a.at(g.fh, LOCK(WRITE_LT, 0, TO_EOF, g.stateid, owner='l')).ok()
            theirs = b.open('nfs', SHARE_BOTH)
            self.assertEqual(b.finish(b.start([PUTFH(f.fh), LOCK(WRITEW_LT, 0, 1, theirs.stateid, owner='b')]), 1).status, Status.DENIED)


class Restart(unittest.TestCase):
    def test_first_start(self):
        """RR-01: what barge keeps, under umask 000, where, and for how long."""
        before = os.umask(0)
        try:
            with Server() as srv:
                put(srv, 'f')
                key = (srv.state / 'barge.key').read_bytes()
                self.assertEqual((len(key), stat.S_IMODE((srv.state / 'barge.key').stat().st_mode)), (16, 0o600))
                srv.client().open('f', deny=DENY_READ)
                self.assertEqual({p.name for p in srv.state.iterdir()}, {'log', 'barge.key', 'barge.numbers', 'barge.boot', 'barge.clients', 'barge.deny'})
                self.assertEqual(os.listdir(srv.export), ['f'])
                srv.restart()
                self.assertEqual((srv.state / 'barge.key').read_bytes(), key)
        finally: os.umask(before)

    def test_rebind(self):
        """RR-02: at once after a kill -9 with a client connected; a second barge on the port gives up."""
        with Server() as srv:
            c = srv.client()
            srv.kill()
            c.disconnect()
            began = time.monotonic()
            srv.start()
            self.assertLess(time.monotonic() - began, 5)
            c = srv.client()
            put(srv, 'f')
            c.open('f', deny=DENY_READ)
            def files(): return {p.relative_to(srv.state): p.read_bytes() for p in srv.state.rglob('*') if p.is_file() and p.name != 'log'}
            kept = files()
            second = subprocess.run([srv.binary, str(srv.port), srv.export], cwd=srv.state, env=dict(os.environ, BARGE_EXPORTS='0'),
                                    capture_output=True, timeout=20)
            self.assertNotEqual(second.returncode, 0)
            self.assertEqual((files(), c.at(c.root, GETATTR('type')).status), (kept, Status.OK))

    def test_client_records(self):
        """RR-03: only a client that is granted state has one, named md5(owner), and it is on disk before the reply."""
        with Server() as srv:
            put(srv, 'f')
            records = srv.state / 'barge.clients'
            owner = b'o' * 1024
            c, denier = srv.client(owner), srv.client('denier')
            denier.open('f', SHARE_BOTH, DENY_BOTH)
            self.assertEqual(c.at(c.walk('f'), READ(BYPASS)).ok().value.data, b'data')
            for name, status in ('f', Status.SHARE_DENIED), ('none', Status.NOENT):
                self.assertEqual(c.at(c.root, OPEN(name)).status, status)
            mine = hashlib.md5(owner).hexdigest()
            self.assertEqual(os.listdir(records), [hashlib.md5(b'denier').hexdigest()])
            c.open('g', SHARE_BOTH, create=UNCHECKED)
            c.open('h', SHARE_BOTH, create=UNCHECKED)
            self.assertEqual((records / mine).read_bytes(), owner)
            self.assertEqual(len(os.listdir(records)), 2)

    @unittest.skipUnless(linux and shutil.which('strace'), 'strace')
    def test_record_before_the_reply(self):
        """RR-03: temporary file, fsync, rename, fsync of the directory, then the reply to OPEN."""
        with Server() as srv:
            c = srv.client('me')
            trace = srv.dir / 'trace'
            with strace(srv, '-y', '-s', '0', '-o', trace, '-e', 'trace=openat,fsync,/rename,/^(sendmsg|write|writev|sendto)$'):
                c.open('f', SHARE_BOTH, create=UNCHECKED)
            mine, calls = hashlib.md5(b'me').hexdigest(), trace.read_text()
            steps = [rf'openat\(.*{mine}\.tmp.*O_CREAT', rf'fsync\(.*{mine}\.tmp', rf'rename\w*\(.*{mine}\.tmp.*{mine}',
                     r'fsync\(\d+<[^>]*/barge\.clients>\)', r'(sendmsg|write|writev|sendto)\(\d+<(socket|TCP)']
            at = 0
            for step in steps:
                found = re.compile(step).search(calls, at)
                self.assertTrue(found, f'{step} not after the step before it in:\n{calls}')
                at = found.end()

    def test_grace_length(self):
        """RR-06: none without a record, stale barge.deny or not; else the longer of LEASE and barge.deny."""
        with Server(lease=1) as srv:
            put(srv, 'f')
            for stale in False, True:
                if stale: (srv.state / 'barge.deny').write_text('9\n'); srv.restart()
                with self.subTest(stale=stale):
                    c = srv.client('me')
                    f = c.open('f', SHARE_BOTH, DENY_READ)
                    c.at(f.fh, LOCKU(0, 1, c.at(f.fh, LOCK(WRITE_LT, 0, 1, f.stateid, owner='l')).ok().value)).ok()
                    c.close(f)
                    c.unmount()
            keeper = srv.client('keeper')
            keeper.open('f')
            srv.kill()
            (srv.state / 'barge.deny').write_text('3\n')
            srv.start()
            began = time.monotonic()
            c = srv.client('new')
            self.assertEqual(c.at(c.root, OPEN('f')).status, Status.GRACE)
            until(lambda: c.at(c.root, OPEN('f')).status != Status.GRACE, 5, 'the end of grace')
            self.assertGreater(time.monotonic() - began, 1.8)  # 3 s, counted in whole seconds, not LEASE's 1

    def test_grace_ends_early(self):
        """RR-07: only when every recorded client has sent its one global RECLAIM_COMPLETE."""
        with Server() as srv:
            put(srv, 'f')
            a, b = srv.client('a'), srv.client('b')
            for c in a, b: c.close(c.open('f'))
            srv.restart()
            for c in a, b: c.reconnect().mount(complete=False)
            stranger = srv.client('stranger')
            a.reclaim_complete()
            f = a.open('f')
            def lock(): return a.at(f.fh, LOCK(READ_LT, 0, 1, f.stateid, owner='l')).status
            self.assertEqual(a.call([RECLAIM_COMPLETE()]).status, Status.COMPLETE_ALREADY)
            b.at(b.root, RECLAIM_COMPLETE(one_fs=True)).ok()
            stranger.open('f')
            self.assertEqual(lock(), Status.GRACE)
            b.reclaim_complete()
            self.assertEqual(lock(), Status.OK)

    def test_reboot_in_grace(self):
        """RR-20: a recorded client that itself restarts in grace has nothing to reclaim, and its RECLAIM_COMPLETE ends the grace."""
        with Server() as srv:
            put(srv, 'f')
            a = srv.client('a')
            a.close(a.open('f'))
            fh = a.walk('f')
            srv.restart()
            a.reconnect().mount(complete=False)
            a = srv.client('a', mount=False).mount(complete=False)
            self.assertEqual(a.at(fh, OPEN(claim=CLAIM_PREVIOUS)).status, Status.RECLAIM_BAD)
            a.reclaim_complete()
            f = a.open('f')
            a.at(f.fh, LOCK(READ_LT, 0, 1, f.stateid, owner='l')).ok()

    def test_who_may_reclaim(self):
        """RR-08, RR-18: CLAIM_PREVIOUS and CLAIM_DELEGATE_PREV, and flag 0x100, in grace and after it."""
        with Server() as srv:
            put(srv, 'f')
            known = srv.client('known'), srv.client('mac', domain='apple.com')
            for c in known: c.close(c.open('f'))
            fh = c.walk('f')
            srv.restart()
            for c in known:
                with self.subTest(c.owner):
                    c.reconnect().mount(complete=False)
                    self.assertEqual(c.call([]).sequence.flags, SeqFlag.RESTART_RECLAIM_NEEDED)
                    c.at(fh, OPEN(claim=CLAIM_PREVIOUS)).ok()
            c = known[0]
            for claim, op in ('CLAIM_DELEGATE_PREV', OPEN('f', claim=CLAIM_DELEGATE_PREV)), ('CLAIM_DELEG_PREV_FH', OPEN(claim=CLAIM_DELEG_PREV_FH)):
                with self.subTest(claim, reclaimed=False): self.assertEqual(c.at(c.root, op).status, Status.NOTSUPP)
            stranger = srv.client('stranger', complete=False)
            self.assertEqual(stranger.at(fh, OPEN(claim=CLAIM_PREVIOUS)).status, Status.RECLAIM_BAD)
            self.assertEqual(stranger.call([]).sequence.flags, 0)
            self.assertEqual(c.reclaim_complete().sequence.flags, SeqFlag.RESTART_RECLAIM_NEEDED)
            self.assertEqual(c.at(fh, OPEN(claim=CLAIM_PREVIOUS)).status, Status.NO_GRACE)
            self.assertEqual(c.at(c.root, OPEN('f', claim=CLAIM_DELEGATE_PREV)).status, Status.NOTSUPP)
            srv.restart(lease=1)
            srv.wait_log('grace period over')
            c.reconnect().mount(complete=False)
            self.assertEqual(c.call([]).sequence.flags, 0)
            self.assertEqual(c.at(fh, OPEN(claim=CLAIM_PREVIOUS)).status, Status.NO_GRACE)

    def test_unfinished_reclaimers(self):
        """RR-10: gone with their state a sweep after grace, for the next restart too; a finished one is untouched."""
        with Server(lease=3) as srv:
            put(srv, 'f', 'g')
            a, b, c = srv.client('a'), srv.client('b'), srv.client('c')
            a.open('f')
            fb, fc = b.open('f', SHARE_READ, DENY_WRITE), c.open('g', SHARE_BOTH)
            def records(): return set(os.listdir(srv.state / 'barge.clients'))
            srv.restart()
            for x in b, c: x.reconnect().mount(complete=False)
            b.at(fb.fh, OPEN(access=SHARE_READ, deny=DENY_WRITE, claim=CLAIM_PREVIOUS)).ok()
            fc.stateid = c.at(fc.fh, OPEN(access=SHARE_BOTH, claim=CLAIM_PREVIOUS)).ok().value.stateid
            c.reclaim_complete()
            self.assertEqual(c.at(c.root, OPEN('f', SHARE_WRITE)).status, Status.SHARE_DENIED)
            self.assertEqual(len(records()), 3)
            until(lambda: alive(c) and b.call([]).status == Status.BADSESSION, 6, "the end of b's session")
            self.assertEqual(records(), {hashlib.md5(b'c').hexdigest()})
            c.open('f', SHARE_WRITE)
            c.write(fc, b'still open')
            srv.restart()
            b.reconnect().mount(complete=False)
            self.assertEqual(b.at(fb.fh, OPEN(claim=CLAIM_PREVIOUS)).status, Status.RECLAIM_BAD)

    @unittest.skipUnless(linux, 'delegations need Linux leases')
    def test_reclaimed_delegations(self):
        """RR-11: granted recalled; returned, it shows the new bytes; kept, it is revoked a lease later; none beside a writer."""
        with Server(lease=2) as srv:
            put(srv, 'changed', 'kept', 'written')
            a, b = srv.client('a'), srv.client('b')
            fs = {n: held(a, n) for n in ('changed', 'kept', 'written')}
            b.open('changed')
            srv.kill()
            put(srv, 'changed', data=b'rewritten')
            srv.start()
            a.reconnect().mount(complete=False)
            b.reconnect().mount()
            b.open('written', SHARE_WRITE)
            began = time.monotonic()
            got = {n: a.at(f.fh, OPEN(claim=CLAIM_PREVIOUS, delegation=1)).ok().value for n, f in fs.items()}
            a.reclaim_complete()
            self.assertIsNone(got['written'].delegation)
            self.assertEqual([got[n].delegation.recall for n in ('changed', 'kept')], [True, True])
            a.at(fs['changed'].fh, DELEGRETURN(got['changed'].delegation.stateid)).ok()
            self.assertEqual(a.at(fs['changed'].fh, READ(got['changed'].stateid)).ok().value.data, b'rewritten')
            kept = got['kept'].delegation.stateid
            until(lambda: test(a, kept) == [Status.DELEG_REVOKED], 5, 'the revocation')
            self.assertGreater(time.monotonic() - began, 1.9)
            self.assertLess(time.monotonic() - began, 3.8)

    def test_state_of_the_last_boot(self):
        """RR-12: BAD_STATEID and STALE_CLIENTID, also when the restart falls in the second of the first start."""
        def used(c, one, two, claim={}):
            """An open and a lock on one file, a delegation where there are any on the other: their stateids."""
            f = c.at(c.root, LOOKUP(one), OPEN(access=SHARE_BOTH, **claim)).ok().value.stateid
            lock = c.at(c.walk(one), LOCK(WRITE_LT, 0, 1, f, owner='l', reclaim=bool(claim))).ok().value
            d = c.at(c.root, LOOKUP(two), OPEN(**claim, **(dict(delegation=1) if claim else {}))).ok().value.delegation
            return dict(open=f, lock=lock, **({'delegation': d.stateid} if d else {}))
        for same in False, True:
            for _ in range(8):
                real, mono = time.time(), time.monotonic()
                if same and guest: time.clock_settime(time.CLOCK_REALTIME, int(real))
                elif same: time.sleep(1 - real % 1)
                second = int(time.time())
                try:
                    with Server() as srv:
                        put(srv, *'fghi')
                        a, b = srv.client('a'), srv.client('b', mount=False)
                        old, clientid, seqid = used(a, 'f', 'g'), a.clientid, a.create_seqid
                        srv.kill()
                        if same and guest: time.clock_settime(time.CLOCK_REALTIME, second)
                        elif not same: until(lambda: int(time.time()) > second, 2)
                        srv.start()
                        if same and int(time.time()) != second: continue
                        b.reconnect().exchange_id()  # the first client of this boot, as a was of the last
                        with self.subTest('client id', same_second=same):
                            self.assertNotEqual(b.clientid, clientid)
                            self.assertEqual(b.compound([CREATE_SESSION(clientid, seqid)]).status, Status.STALE_CLIENTID)
                        a.reconnect().mount(complete=False)
                        used(a, 'h', 'i', dict(claim=CLAIM_PREVIOUS))
                        for what, sid in old.items():
                            with self.subTest(what, same_second=same): self.assertEqual(test(a, sid), [Status.BAD_STATEID])
                        break
                finally:
                    if same and guest: time.clock_settime(time.CLOCK_REALTIME, real + time.monotonic() - mono)
            else: self.fail('eight restarts, none within one second')

    def test_opens_in_grace(self):
        """RR-15: a client that sent RECLAIM_COMPLETE, without and with a barge.deny left behind."""
        grace = {'reads': (DENY_READ, DENY_BOTH), 'left behind': (DENY_NONE, DENY_READ, DENY_WRITE, DENY_BOTH)}
        for case in 'reads', 'left behind':
            with self.subTest(case), Server() as srv:
                put(srv, 'f')
                keeper = srv.client('keeper')  # it never comes back, so grace lasts
                keeper.open('f', deny=DENY_READ if case == 'left behind' else DENY_NONE)
                srv.restart()
                c = srv.client('c')
                fh = c.walk('f')
                got = {}
                for deny in DENY_NONE, DENY_READ, DENY_WRITE, DENY_BOTH:
                    r = c.at(c.root, OPEN('f', SHARE_READ, deny))
                    got[deny] = r.status
                    if r.status == Status.OK: c.at(fh, CLOSE(r.value.stateid)).ok()
                self.assertEqual(got, {d: Status.GRACE if d in grace[case] else Status.OK for d in got})
                special = Status.GRACE if case == 'left behind' else Status.OK
                self.assertEqual([c.at(fh, op).status for op in (READ(ANON), READ(BYPASS), WRITE(b'x', ANON), WRITE(b'x', BYPASS))],
                                 [special, Status.OK, special, special])

    def test_barge_deny(self):
        """RR-16: written with LEASE by the first open that denies reads, rewritten under a longer one, gone with the last."""
        with Server(lease=1) as srv:
            put(srv, 'f')
            deny, c = srv.state / 'barge.deny', srv.client('c')
            def denied(): f = c.open('f', deny=DENY_READ); self.assertEqual(deny.read_text().split(), ['1']); return f
            for how in 'close', 'downgrade':
                with self.subTest(how):
                    f = denied()
                    if how == 'close': c.close(f)
                    else: f.stateid = c.at(f.fh, OPEN_DOWNGRADE(f.stateid, SHARE_READ, DENY_NONE)).ok().value
                    until(lambda: alive(c) and not deny.exists(), 3, 'barge.deny removed')
            c.close(f)
            f = denied()
            srv.restart(lease=3)
            c.reconnect().mount(complete=False)
            f.stateid = c.at(f.fh, OPEN(deny=DENY_READ, claim=CLAIM_PREVIOUS)).ok().value.stateid
            with self.subTest('a longer lease'): self.assertEqual(deny.read_text().split(), ['3'])
            c.close(f)
            time.sleep(1.2)  # a sweep, in grace
            self.assertTrue(deny.exists(), 'removed during the grace period')
            c.reclaim_complete()
            until(lambda: not deny.exists(), 3, 'barge.deny removed after grace')


@unittest.skipUnless(linux, 'delegations need Linux leases')
class Delegations(unittest.TestCase):
    def test_who_gets_one(self):
        """DEL-01: a read open with a back channel and no writer; none at all under DELEGATIONS 0."""
        with Server() as srv:
            put(srv, *'fgh')
            a, b = srv.client('a'), srv.client('b')
            deaf = srv.client('deaf', mount=False).mount(flags=0)
            self.assertIsNone(deaf.open('f').delegation)
            for access in SHARE_WRITE, SHARE_BOTH: self.assertIsNone(a.open('g', access).delegation)
            self.assertIsNone(a.open('g').delegation, 'an upgrade of a write open')
            w = b.open('h', SHARE_WRITE)
            self.assertIsNone(a.open('h').delegation, "beside another client's writer")
            b.close(w)
            held(a, 'h', owner='again')
            held(a, 'f')
            srv.restart(delegations=0)
            for c in a, b: c.reconnect().mount()
            self.assertIsNone(a.open('f').delegation)
            b.call([PUTROOTFH(), SAVEFH(), RENAME('f', 'f2')]).ok()

    def test_local_writer(self):
        """DEL-04: held up until DELEGRETURN, or until a lease and a sweep have passed; a reader is no writer."""
        ops = {'open': lambda p: os.close(os.open(p, os.O_WRONLY)), 'append': lambda p: subprocess.run(['sh', '-c', 'echo >> "$0"', p], check=True),
               'truncate': lambda p: os.truncate(p, 0)}
        with ThreadPoolExecutor() as pool, Server(lease=1) as srv:
            put(srv, *ops, 'silent')
            c = srv.client()
            for n, op in ops.items():
                with self.subTest(n):
                    f = held(c, n)
                    (srv.export / n).read_bytes()
                    self.assertEqual(c.callbacks, [])
                    writer = pool.submit(op, srv.export / n)
                    self.assertEqual(c.recall(2).stateid, f.delegation.stateid)
                    self.assertFalse(writer.done())
                    give_back(c, f)
                    writer.result(2)
                    c.callbacks.clear()
            f = held(c, 'silent')
            began = time.monotonic()
            pool.submit(ops['open'], srv.export / 'silent').result(10)
            self.assertTrue(0.9 < time.monotonic() - began < 2.9, time.monotonic() - began)
            self.assertEqual((len(c.callbacks), test(c, f.delegation.stateid)), (1, [Status.DELEG_REVOKED]))

    def test_recall_after_an_unanswered_one(self):
        """DEL-04: a callback the client never replied to does not keep the next delegation's recall from it."""
        with ThreadPoolExecutor() as pool, Server(lease=1) as srv:
            put(srv, 'f', 'g')
            c = srv.client()
            f = held(c, 'f')
            c.cb_script.append(CbReply(drop=True))
            pool.submit(os.truncate, srv.export / 'f', 0).result(10)
            c.recall()
            c.at(f.fh, FREE_STATEID(f.delegation.stateid)).ok()
            g = held(c, 'g')
            writer = pool.submit(os.truncate, srv.export / 'g', 0)
            try: self.assertEqual(c.recall(1.5).stateid, g.delegation.stateid)
            finally: writer.result(10)

    def test_changes_no_lease_sees(self):
        """DEL-07: each recalled within a second; other files of the folder cost nothing, not even a watch."""
        ops = {'rename over': lambda p: os.rename(p.with_name('new'), p), 'rename': lambda p: os.rename(p, p.with_name('moved')),
               'unlink': os.unlink, 'link': lambda p: os.link(p, p.with_name('linked')), 'chmod': lambda p: os.chmod(p, 0o600),
               'chown': lambda p: os.chown(p, os.getuid(), 12), 'touch': os.utime}
        with Server(lease=30) as srv:
            put(srv, *(f'{i}' for i in range(4000)), *ops, 'new', data=b'')
            c = srv.client()
            f = held(c, '0')
            for i in range(1, 501): p = srv.export / f'{i}'; [p.unlink, lambda: p.chmod(0o600), lambda: p.write_bytes(b'x')][i % 3]()
            fds = f'/proc/{srv.proc.pid}/fdinfo'
            def watches():
                for fd in os.listdir(fds):
                    with open(f'{fds}/{fd}') as info: yield from (line for line in info if line.startswith('inotify wd:'))
            self.assertEqual(len(list(watches())), 1)
            for n, op in ops.items():
                with self.subTest(n):
                    g = held(c, n)
                    op(srv.export / n)
                    self.assertEqual(c.recall(1).stateid, g.delegation.stateid)
                    give_back(c, g)
            self.assertEqual((test(c, f.delegation.stateid), len(c.callbacks)), ([Status.OK], len(ops)))

    @unittest.skipUnless(shutil.which('strace'), 'strace')
    def test_lost_notification(self):
        """DEL-08: the sweep finds the change, every min(10, max(1, LEASE / 3)) s."""
        with contextlib.ExitStack() as stack:
            waits = {}
            for lease, sweep in (2, 1), (5, 1), (90, 10):
                srv = stack.enter_context(Server(lease=lease))
                put(srv, 'f')
                c = srv.client()
                with strace(srv, '-o', '/dev/null', '-e', 'trace=inotify_add_watch', '-e', 'inject=inotify_add_watch:retval=77'): f = held(c, 'f')
                (srv.export / 'f').chmod(0o600)
                waits[lease] = c, f, time.monotonic(), sweep
            for lease, (c, f, began, sweep) in waits.items():
                with self.subTest(lease=lease):
                    self.assertEqual(c.recall(sweep + 1).stateid, f.delegation.stateid)
                    self.assertLess(c.callbacks[0].time - began, sweep + 0.5)

    def test_callback_header(self):
        """DEL-12: AUTH_SYS and the session's minor version."""
        with Server() as srv:
            for minor in 1, 2:
                put(srv, f'{minor}')
                c = srv.client(minor=minor)
                held(c, f'{minor}')
                (srv.export / f'{minor}').chmod(0o600)
                cb = c.recall()
                self.assertEqual((cb.cred[0], cb.minor, cb.session, cb.program), (1, minor, c.session, c.program))

    def test_revoked(self):
        """DEL-16: a client learns of it, sees DELEG_REVOKED wherever the stateid is used, and frees it either way."""
        with btrfs(), Server(lease=1) as srv:
            put(srv, 'f', 'g', 'target')
            c = srv.client()
            f, g, to = held(c, 'f'), held(c, 'g'), c.open('target', SHARE_WRITE)
            for n in 'fg': (srv.export / n).chmod(0o600)
            sid = f.delegation.stateid
            until(lambda: test(c, sid, g.delegation.stateid) == [Status.DELEG_REVOKED] * 2, 5, 'the revocation')
            self.assertEqual(c.call([]).sequence.flags, SeqFlag.RECALLABLE_STATE_REVOKED)
            onto = [PUTFH(f.fh), SAVEFH(), PUTFH(to.fh)]
            for what, r in dict(read=c.at(f.fh, READ(sid)), read_plus=c.at(f.fh, READ_PLUS(sid)), seek=c.at(f.fh, SEEK(sid, 0)),
                                copy=c.call([*onto, COPY(sid, to.stateid)]), clone=c.call([*onto, CLONE(sid, to.stateid)]),
                                delegate_cur=c.at(c.root, OPEN('f', claim=CLAIM_DELEGATE_CUR, delegation=sid)),
                                deleg_cur_fh=c.at(f.fh, OPEN(claim=CLAIM_DELEG_CUR_FH, delegation=sid))).items():
                with self.subTest(what): self.assertEqual(r.status, Status.DELEG_REVOKED)
            c.call([FREE_STATEID(sid)]).ok()
            self.assertEqual(c.call([]).sequence.flags, SeqFlag.RECALLABLE_STATE_REVOKED)
            give_back(c, g)
            self.assertEqual((c.call([]).sequence.flags, test(c, sid, g.delegation.stateid)), (0, [Status.BAD_STATEID] * 2))

    def test_rebind(self):
        """DEL-25: a waiting recall goes 20 to 200 ms after the bind, which does not extend its lease."""
        with Server(lease=2) as srv:
            put(srv, 'f')
            c = srv.client()
            f = held(c, 'f')
            c.reconnect()
            srv.wait_log('connection closed')
            (srv.export / 'f').chmod(0o600)
            srv.wait_log('waits for BIND_CONN_TO_SESSION')
            began = time.monotonic()
            time.sleep(1.5)
            bound = time.monotonic()
            c.bind()
            self.assertTrue(0.02 <= c.recall(1).time - bound <= 0.2, c.callbacks[0].time - bound)
            until(lambda: test(c, f.delegation.stateid) == [Status.DELEG_REVOKED], 5, 'the revocation')
            self.assertTrue(1.9 < time.monotonic() - began < 3.4, time.monotonic() - began)

    def test_new_session(self):
        """DEL-26: a waiting recall goes to the back channel of the session the client makes instead of a bind."""
        with Server() as srv:
            put(srv, 'f')
            c = srv.client()
            f = held(c, 'f')
            c.reconnect()
            srv.wait_log('connection closed')
            (srv.export / 'f').chmod(0o600)
            srv.wait_log('waits for BIND_CONN_TO_SESSION')
            c.create_session()
            self.assertEqual(test(c, f.delegation.stateid), [Status.OK])
            cb = c.recall(1.5)
            self.assertEqual((cb.stateid, cb.session), (f.delegation.stateid, c.session))

    def test_one_back_channel(self):
        """DEL-30: the connection bound last; an older one closing changes nothing, and none takes over from it."""
        with Server() as srv:
            put(srv, *'fgh')
            c = srv.client()
            fs = {n: held(c, n) for n in 'fgh'}
            def recalled(n, conn):
                (srv.export / n).chmod(0o600)
                cb = c.recall()
                self.assertEqual((cb.stateid, cb.conn), (fs[n].delegation.stateid, conn))
            one, two, three = c.conn, c.connect(), c.connect()
            c.bind(conn=two)
            recalled('f', two)
            one.close()
            srv.wait_log('connection closed')
            self.assertEqual(c.call([], conn=three).sequence.flags, 0)
            recalled('g', two)
            two.close()
            srv.wait_log('connection closed', 2)
            self.assertEqual(c.call([], conn=three).sequence.flags, SeqFlag.CB_PATH_DOWN)
            (srv.export / 'h').chmod(0o600)
            srv.wait_log('waits for BIND_CONN_TO_SESSION')
            with self.assertRaises(TimeoutError): c.recall(0.2)

    def test_holder_keeps_it(self):
        """DEL-32, DEL-35: its own changes recall nothing and leave the lease in place; losing the last name recalls."""
        with btrfs(), Server(lease=30) as srv:
            c = srv.client()
            put(srv, 'source', data=bytes(8192))
            source = c.open('source', SHARE_BOTH)
            root, copying = [PUTROOTFH(), SAVEFH()], [PUTFH(source.fh), SAVEFH()]
            def named(f, *ops): return [PUTFH(f.fh), OPENATTR(), *ops]
            keeps = {  # with w, an open of the same owner for writing
                'write': lambda n, f, w: [PUTFH(f.fh), WRITE(b'x', w)], 'mode': lambda n, f, w: [PUTFH(f.fh), SETATTR({'mode': 0o600})],
                'size': lambda n, f, w: [PUTFH(f.fh), SETATTR({'size': 1}, w)], 'mtime': lambda n, f, w: [PUTFH(f.fh), SETATTR({'time_modify_set': 5})],
                'copy': lambda n, f, w: [*copying, PUTFH(f.fh), COPY(source.stateid, w)],
                'clone': lambda n, f, w: [*copying, PUTFH(f.fh), CLONE(source.stateid, w)],
                'allocate': lambda n, f, w: [PUTFH(f.fh), ALLOCATE(w, 0, 8192)], 'deallocate': lambda n, f, w: [PUTFH(f.fh), DEALLOCATE(w, 0, 2)],
                'truncating open': lambda n, f, w: [PUTROOTFH(), OPEN(n, SHARE_BOTH, create=UNCHECKED, attrs={'size': 0})],
                'rename': lambda n, f, w: [*root, RENAME(n, n + '.moved')], 'link': lambda n, f, w: [PUTFH(f.fh), SAVEFH(), PUTROOTFH(), LINK(n + '.link')],
                'remove one of two': lambda n, f, w: [PUTROOTFH(), REMOVE(n + '.second')],
                'named create': lambda n, f, w: named(f, OPEN('new', SHARE_BOTH, create=UNCHECKED)),
                'named write': lambda n, f, w: named(f, OPEN('attr', SHARE_BOTH), WRITE(b'xy', CURRENT)),
                'named truncate': lambda n, f, w: named(f, OPEN('attr', SHARE_BOTH, create=UNCHECKED, attrs={'size': 0})),
                'named size': lambda n, f, w: named(f, OPEN('attr', SHARE_BOTH), SETATTR({'size': 1}, CURRENT)),
                'named remove': lambda n, f, w: named(f, REMOVE('attr')),
                'named rename': lambda n, f, w: [*named(f, SAVEFH()), RENAME('attr', 'other')]}
            loses = {'remove': lambda n, f, w: [PUTROOTFH(), REMOVE(n)], 'rename over': lambda n, f, w: [*root, RENAME('over', n)]}
            put(srv, 'over', *(f'after {n}' for n in keeps))
            for n, ops in {**keeps, **loses}.items():
                with self.subTest(n):
                    put(srv, n)
                    if n == 'remove one of two': os.link(srv.export / n, srv.export / f'{n}.second')
                    if n.startswith('named'): os.setxattr(srv.export / n, 'user.attr', b'value')
                    f = held(c, n)
                    w = c.open(n, SHARE_BOTH).stateid
                    r = c.call(ops(n, f, w))
                    if n == 'clone' and r.status == Status.NOTSUPP: self.skipTest('no reflinks here')
                    self.assertEqual(r.status, Status.OK, r)
                    if n in keeps:
                        # a change seen after it, on another file, is recalled first: nothing was sent for this one
                        after = held(c, f'after {n}')
                        (srv.export / f'after {n}').chmod(0o600)
                        self.assertEqual(c.recall().stateid, after.delegation.stateid)
                        give_back(c, after)
                        now = next(p for p in (srv.export / n, srv.export / f'{n}.moved') if p.exists())
                        with self.assertRaises(BlockingIOError): os.open(now, os.O_WRONLY | os.O_NONBLOCK)  # the lease holds
                    self.assertEqual(c.recall().stateid, f.delegation.stateid)
                    give_back(c, f)

    def test_another_clients_change(self):
        """DEL-36: DELAY and one recall, the file as it was, until the holder has returned its delegation."""
        with btrfs(), Server(lease=30) as srv:
            a, b = srv.client('a'), srv.client('b')
            put(srv, 'source', 'over', data=bytes(8192))
            source = b.open('source', SHARE_BOTH)
            root, copying = [PUTROOTFH(), SAVEFH()], [PUTFH(source.fh), SAVEFH()]
            def attr(f, *ops): return [PUTFH(f.fh), OPENATTR(), *ops]
            # a file is written by an open, which is what waits then, or by a special stateid
            def opened(n, *ops): return [PUTROOTFH(), OPEN(n, SHARE_BOTH), *ops]
            changes = {
                'rename': lambda n, f: [*root, RENAME(n, n + '.moved')], 'rename over': lambda n, f: [*root, RENAME('over', n)],
                'link': lambda n, f: [PUTFH(f.fh), SAVEFH(), PUTROOTFH(), LINK(n + '.link')], 'remove': lambda n, f: [PUTROOTFH(), REMOVE(n)],
                'mode': lambda n, f: [PUTFH(f.fh), SETATTR({'mode': 0o600})], 'mtime': lambda n, f: [PUTFH(f.fh), SETATTR({'time_modify_set': 5})],
                'size': lambda n, f: [PUTFH(f.fh), SETATTR({'size': 1}, ANON)], 'write': lambda n, f: [PUTFH(f.fh), WRITE(b'x', BYPASS)],
                'open, size': lambda n, f: opened(n, SETATTR({'size': 1}, CURRENT)), 'open, write': lambda n, f: opened(n, WRITE(b'x', CURRENT)),
                'open, copy': lambda n, f: [*copying, *opened(n, COPY(source.stateid, CURRENT))],
                'open, clone': lambda n, f: [*copying, *opened(n, CLONE(source.stateid, CURRENT))],
                'open, allocate': lambda n, f: opened(n, ALLOCATE(CURRENT, 0, 8192)), 'open, deallocate': lambda n, f: opened(n, DEALLOCATE(CURRENT, 0, 2)),
                'truncating open': lambda n, f: [PUTROOTFH(), OPEN(n, SHARE_BOTH, create=UNCHECKED, attrs={'size': 0})],
                'named create': lambda n, f: attr(f, OPEN('new', SHARE_BOTH, create=UNCHECKED)), 'named write': lambda n, f: attr(f, LOOKUP('attr'), WRITE(b'xy')),
                'named remove': lambda n, f: attr(f, REMOVE('attr')), 'named rename': lambda n, f: [*attr(f, SAVEFH()), RENAME('attr', 'other')]}
            def seen(n):
                p, st = srv.export / n, os.stat(srv.export / n)
                return (p.read_bytes(), {x: os.getxattr(p, x) for x in os.listxattr(p)}, st.st_mode, st.st_nlink, st.st_ctime_ns, sorted(os.listdir(srv.export)))
            for n, ops in changes.items():
                with self.subTest(n):
                    put(srv, n)
                    os.setxattr(srv.export / n, 'user.attr', b'value')
                    f = held(a, n)
                    a.callbacks.clear()
                    before = seen(n)
                    self.assertEqual(b.call(ops(n, f)).status, Status.DELAY)
                    self.assertEqual(a.recall().stateid, f.delegation.stateid)
                    self.assertEqual(b.call(ops(n, f)).status, Status.DELAY)
                    self.assertEqual((seen(n), len(a.callbacks)), (before, 1))
                    give_back(a, f)
                    r = b.call(ops(n, f))
                    if n == 'open, clone' and r.status == Status.NOTSUPP: continue
                    self.assertEqual(r.status, Status.OK)
                    self.assertNotEqual(seen(n) if n not in ('rename', 'remove') else None, before)

            put(srv, 'two')
            f, theirs = held(a, 'two'), held(b, 'two')
            a.callbacks.clear()
            self.assertEqual(a.call([PUTROOTFH(), OPEN('two', SHARE_BOTH)]).status, Status.DELAY)
            self.assertEqual(b.recall().stateid, theirs.delegation.stateid)
            give_back(b, theirs)
            a.write(a.open('two', SHARE_BOTH), b'x')
            self.assertEqual((test(a, f.delegation.stateid), a.callbacks), ([Status.OK], []))

    def test_reader_that_keeps_reopening(self):
        """DEL-38: it gets no new delegation, so another client's REMOVE goes through (the 60 s: src/tests_state.zig)."""
        with Server() as srv:
            put(srv, 'f')
            a, b = srv.client('a'), srv.client('b')
            f = held(a, 'f')
            self.assertEqual(b.at(b.root, REMOVE('f')).status, Status.DELAY)
            self.assertEqual(a.recall().stateid, f.delegation.stateid)
            a.close(f)
            give_back(a, f)
            for _ in range(3):
                f = a.open('f')
                self.assertIsNone(f.delegation)
                a.close(f)
            b.at(b.root, REMOVE('f')).ok()

    def test_hard_links(self):
        """DEL-39: a delegation taken through one name answers for the others, in a nested export too."""
        with Server(dirs=['sub'], exports='{export} *(rw)\n{export}/sub *(rw)\n') as srv:
            a, b = srv.client('a'), srv.client('b')
            for n, other in ('one', 'link'), ('two', 'sub/link'):
                with self.subTest(other):
                    put(srv, n)
                    os.link(srv.export / n, srv.export / other)
                    f = held(a, n)
                    self.assertEqual(b.at(b.walk(other), SETATTR({'mode': 0o600})).status, Status.DELAY)
                    self.assertEqual(a.recall().stateid, f.delegation.stateid)

    @unittest.skipUnless(guest, 'all_squash needs root')
    def test_refused_changes(self):
        """DEL-41: COMMIT, and what a directory's mode, a file as the directory or a read-only export refuses, recall nothing."""
        with Server(squash='1000:1000', dirs=['locked', 'open']) as srv:
            put(srv, 'locked/f', 'open/g')
            os.chown(srv.export / 'open', 1000, 1000)
            a, b = srv.client('a'), srv.client('b')
            f = held(a, 'locked/f')
            locked, opened, g = b.walk('locked'), b.walk('open'), b.walk('open/g')
            def rename(source, old, target, new): return b.call([PUTFH(source), SAVEFH(), PUTFH(target), RENAME(old, new)])
            for what, r, status in (
                    ('commit', b.at(f.fh, COMMIT()), Status.OK), ('remove', b.at(locked, REMOVE('f')), Status.ACCESS),
                    ('rename out', rename(locked, 'f', opened, 'f'), Status.ACCESS), ('rename over', rename(opened, 'g', locked, 'f'), Status.ACCESS),
                    ('link out of nowhere', b.call([PUTFH(g), SAVEFH(), PUTFH(locked), LINK('g')]), Status.ACCESS),
                    ('link of it', b.call([PUTFH(f.fh), SAVEFH(), PUTFH(locked), LINK('g')]), Status.ACCESS),
                    ('remove in a file', b.at(f.fh, REMOVE('f')), Status.NOTDIR), ('rename in a file', rename(f.fh, 'f', opened, 'f'), Status.NOTDIR)):
                with self.subTest(what): self.assertEqual(r.status, status)
            self.assertEqual((test(a, f.delegation.stateid), a.callbacks), ([Status.OK], []))
            srv.restart(writable=0)
            for c in a, b: c.reconnect().mount()
            f = held(a, 'open/g')
            for what, r in (('remove', b.at(opened, REMOVE('g'))), ('rename', rename(opened, 'g', opened, 'h')), ('mode', b.at(g, SETATTR({'mode': 0o600}))),
                            ('link', b.call([PUTFH(g), SAVEFH(), PUTFH(opened), LINK('h')]))):
                with self.subTest(what, export='ro'): self.assertEqual(r.status, Status.ROFS)
            self.assertEqual((test(a, f.delegation.stateid), a.callbacks), ([Status.OK], []))


def btrfs():
    """Servers made inside live on the guest's btrfs, which has reflinks."""
    return mock.patch.object(tempfile, 'tempdir', '/btrfs') if guest else contextlib.nullcontext()


if __name__ == '__main__':
    unittest.main()
