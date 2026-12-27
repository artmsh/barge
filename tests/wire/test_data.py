"""READ, WRITE, the NFSv4.2 data operations and the running service: RP, WP, NX and SV in docs/qa/scenarios.md."""
import contextlib, itertools, os, re, resource, shutil, signal, socket, stat, struct, subprocess, sys, tempfile, threading, time, unittest
from pathlib import Path
from nfs4 import (ALLOCATE, ANON, BYPASS, CLAIM_FH, CLAIM_PREVIOUS, CLONE, CLOSE, COMMIT, COPY, CREATE, CURRENT, Channel, Conn,
                  DATA_SYNC, DEALLOCATE, DELEGRETURN, DENY_WRITE, EXCLUSIVE4_1, FILE_SYNC, Ftype, GETATTR, GETFH, GUARDED, LINK, LOOKUP,
                  NfsError, OPEN, OPENATTR, Op, PUTFH, PUTROOTFH, READ, READDIR, READ_PLUS, REMOVE, RENAME, RESTOREFH, SAVEFH, SEEK,
                  SETATTR, SHARE_BOTH, SHARE_READ, SHARE_WRITE, Server, Status, UNCHECKED, UNSTABLE, WRITE, u32)

linux = sys.platform == 'linux'
vm = linux and os.geteuid() == 0 and socket.gethostname() == 'barge-vm'  # may mount, trace and freeze
KIB, MIB, GIB = 1 << 10, 1 << 20, 1 << 30
in_vm = unittest.skipUnless(vm, 'needs root in the test guest (tools/vm)')


def quiet(count, still=0.15, timeout=10):
    """Wait until count() has not changed for a moment, and return it."""
    seen, since, end = count(), time.monotonic(), time.monotonic() + timeout
    while time.monotonic() - since < still:
        if time.monotonic() > end: raise TimeoutError('never quiet')
        time.sleep(0.01)
        if (now := count()) != seen: seen, since = now, time.monotonic()
    return seen


class Deaf(Conn):
    """A connection that reads nothing until drain()."""
    def __init__(self, client):
        self.sock, self.sending, self.error = socket.socket(), threading.Lock(), None
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        self.sock.settimeout(10)
        self.sock.connect(client.address)
        client.conns.append(self)
    def drain(self, records=None):
        """Read to the end, or so many records, and return those that came whole, by xid."""
        whole, data = {}, bytearray()
        with contextlib.suppress(ConnectionError):
            while len(whole) != records and (part := self.sock.recv(1 << 20)):
                data += part
                while len(data) >= 8:
                    size, xid = int.from_bytes(data[:4]) & 0x7fffffff, int.from_bytes(data[4:8])
                    if len(data) < 4 + size: break
                    whole[xid] = bytes(data[4:4 + size])
                    del data[:4 + size]
        return whole
    def reset(self):
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
        self.sock.close()


class Held:
    """Takes a request in place of a connection, for the test to send."""
    def send(self, record, fragment=None): self.data = u32(0x80000000 | len(record)) + record


@contextlib.contextmanager
def strace(srv, *how):
    """Trace barge; yields a function that returns the lines traced since its last call."""
    out = srv.state / 'strace'
    out.write_bytes(b'')
    p = subprocess.Popen(['strace', '-f', '-o', out, *how, '-p', str(srv.proc.pid)], stderr=subprocess.PIPE, text=True)
    try:
        while 'attached' not in (line := p.stderr.readline()):
            if not line: raise RuntimeError('strace did not attach')
        seen = 0
        def lines():
            nonlocal seen
            quiet(lambda: out.stat().st_size, 0.05)
            new, seen = out.read_text()[seen:], out.stat().st_size
            return new.splitlines()
        yield lines
    finally:
        p.send_signal(signal.SIGINT)
        p.wait(10)
        p.stderr.close()


@contextlib.contextmanager
def small_disk(mib=16):
    """The path of an ext4 filesystem of so many MiB."""
    with tempfile.TemporaryDirectory(prefix='barge-disk-') as d:
        image, at = Path(d, 'image'), Path(d, 'mnt')
        at.mkdir()
        with open(image, 'wb') as f: f.truncate(mib * MIB)
        subprocess.run(['mkfs.ext4', '-q', '-F', '-b', '4096', '-m', '0', '-O', '^has_journal', image], check=True, stderr=subprocess.DEVNULL)
        subprocess.run(['modprobe', '-q', 'loop'])
        subprocess.run(['mount', '-o', 'loop', image, at], check=True)
        try: yield at
        finally: subprocess.run(['umount', at], check=True)


class Wire(unittest.TestCase):
    @contextlib.contextmanager
    def row(self, srv, c, **params):
        """A subTest after which barge must still answer. A crash or a lost connection fails it, and the next row gets a
        running server and a mounted client; a file opened before is lost."""
        with self.subTest(**params):
            try:
                seen = len(srv.log)
                yield
                c.call([]).ok()
            except (ConnectionError, TimeoutError) as e:
                with contextlib.suppress(subprocess.TimeoutExpired): srv.proc.wait(0.3)
                said = next((line for line in srv.log[seen:].splitlines() if 'panic: ' in line), None)  # its trace can take long
                why = f'barge died: {said}' if said or srv.proc.poll() is not None else f'{type(e).__name__}: {e}'
                srv.restart()
                c.reconnect().mount()
                self.fail(why)

    def pair(self, c, source, target, *ops):
        return c.call([PUTFH(source.fh), SAVEFH(), PUTFH(target.fh), *ops])


class ReadPath(Wire):
    def test_transfer_sizes(self):
        """RP-01: the sizes granted, maxread, and a READ count above it."""
        data = os.urandom(MIB + 10)
        with Server() as srv:
            (srv.export / 'f').write_bytes(data)
            for asked in 64 * KIB, MIB + 4 * KIB, 4 * MIB:
                with self.subTest(asked=asked):
                    c = srv.client(mount=False)
                    c.exchange_id()
                    fore = c.create_session(fore=Channel(request=asked, response=asked)).fore
                    self.assertEqual((fore.request, fore.response), (min(asked, MIB + 4 * KIB),) * 2)
                    c.reclaim_complete()
                    self.assertEqual(c.getattr(c.walk(), 'maxread'), {'maxread': MIB})
            fh = c.walk('f')
            for count, offset, after in itertools.product((MIB + 1, 2**32 - 1), (0, 10), ((), (GETFH(),))):
                with self.subTest(count=count, offset=offset, last=not after):
                    r = c.at(fh, READ(ANON, offset, count), *after).ok().get(Op.READ)
                    self.assertTrue(r.data == data[offset:offset + MIB], f'{len(r.data)} bytes')
                    self.assertEqual(r.eof, offset == 10)

    def test_read_past_the_end(self):
        """RP-03: READ at and past the end of the file, up to the last offset there is (RFC 8881 18.22.3)."""
        with Server() as srv:
            (srv.export / 'f').write_bytes(b'0123456789')
            c = srv.client()
            fh = c.walk('f')
            for offset, after in itertools.product((9, 10, 11, 2**63 - 1, 2**63, 2**64 - 1), ((), (GETFH(),))):
                with self.row(srv, c, offset=offset, last=not after):
                    r = c.at(fh, READ(ANON, offset, 100), *after).ok().get(Op.READ)
                    self.assertEqual((r.data, r.eof), (b'0123456789'[offset:], True))

    @in_vm
    def test_sendfile(self):
        """RP-04: READ goes out by sendfile when it is last and not cached, and only then; TCP_NODELAY."""
        data = os.urandom(MIB)
        with Server() as srv:
            (srv.export / 'f').write_bytes(data)
            c = srv.client()
            fh = c.walk('f')
            with strace(srv, '-e', 'trace=/^(sendfile|pread|read$|readv|setsockopt)') as traced:
                for count, how in itertools.product((0, 1, 3, 4, MIB), ('last', 'not last', 'cached')):
                    if how == 'cached' and count == MIB: continue
                    with self.subTest(count=count, how=how):
                        traced()
                        r = c.at(fh, READ(ANON, 0, count), *[GETFH()] * (how == 'not last'), cachethis=how == 'cached').ok()
                        self.assertTrue(r.get(Op.READ).data == data[:count])
                        lines = traced()
                        self.assertEqual(any('sendfile' in s for s in lines), how == 'last' and count > 0, lines)
                        self.assertEqual(any('pread' in s for s in lines), how != 'last' and count > 0, lines)
                for _ in range(3): srv.client()
                self.assertEqual(sum('TCP_NODELAY, [1]' in s for s in traced()), 3)

    def test_large_files(self):
        """RP-05: offsets at and past 2 and 4 GiB, over a restart, in every operation that takes one."""
        block = os.urandom(8 * KIB)
        with Server() as srv:
            c = srv.client()
            f = c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o644})
            for at in 2 * GIB, 4 * GIB: c.write(f, block, at - 4 * KIB, UNSTABLE)
            c.at(f.fh, COMMIT()).ok()
            srv.restart()
            c.reconnect().mount()
            for at in 2 * GIB, 4 * GIB:
                with self.subTest(at=at): self.assertTrue(c.read(f.fh, at - 4 * KIB, 8 * KIB) == block)
            f, g = c.open('f', SHARE_BOTH), c.open('g', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o644})
            c.at(f.fh, SETATTR({'size': 5 * GIB}, f.stateid)).ok()
            self.assertEqual(os.stat(srv.export / 'f').st_size, 5 * GIB)
            tail = 4 * GIB + 512 * MIB
            c.write(f, block, tail)
            self.assertEqual(vars(c.at(f.fh, SEEK(f.stateid, 4 * GIB + MIB)).ok().value), dict(eof=False, offset=tail))
            self.assertEqual(c.at(f.fh, READ_PLUS(f.stateid, tail, 8 * KIB)).ok().value.contents, [(tail, block)])
            self.assertEqual(self.pair(c, f, g, COPY(f.stateid, g.stateid, tail, 4 * GIB, 8 * KIB)).ok().value.count, 8 * KIB)
            self.assertTrue(c.read(g, 4 * GIB) == block)
            if linux:
                c.at(g.fh, ALLOCATE(g.stateid, 5 * GIB, MIB)).ok()
                self.assertEqual(os.stat(srv.export / 'g').st_size, 5 * GIB + MIB)

    def stalled(self, srv, c, reads=16, *after):
        """READs of 1 MiB, the one on slot n at offset n, on a connection nobody reads; returns once barge is stuck sending."""
        fh, conn, seen = c.walk('big'), Deaf(c), srv.log.count('  READ ')
        calls = [c.start([PUTFH(fh), READ(ANON, slot, MIB), *after], slot=slot, conn=conn) for slot in range(reads)]
        srv.wait_log('  READ ', seen + 1)  # before that, a slow start looks quiet too
        ran = quiet(lambda: srv.log.count('  READ ')) - seen
        return conn, calls, ran

    def test_file_shrinks_mid_send(self):
        """RP-06: a file cut while READ sends it closes the connection and gives the slot back; a client that hangs up does not."""
        data = os.urandom(2 * MIB)
        with Server(slots=64) as srv:
            (srv.export / 'big').write_bytes(data)
            c = srv.client()
            conn, calls, _ = self.stalled(srv, c)
            os.truncate(srv.export / 'big', 30)
            whole = conn.drain()  # to the end of the connection
            cut = re.search(r'the file gave \d+ of the 1048576 bytes READ promised at offset (\d+)', srv.log)
            self.assertIsNotNone(cut, 'no reply was cut short')
            call = calls[int(cut[1])]
            self.assertNotIn(call.xid, whole)
            self.assertEqual(c.resend(call).ok().value.data, data[call.slot:30])
            (srv.export / 'big').write_bytes(data)
            c = srv.client()
            closed = srv.log.count('connection closed')
            before = len(srv.log)
            conn, calls, _ = self.stalled(srv, c)
            conn.reset()
            srv.wait_log('connection closed', closed + 1)
            log = srv.log[before:]
            for call in calls:
                with self.subTest(slot=call.slot, ran=(ran := f'READ "/big" offset {call.slot} count' in log)):
                    self.assertIn(c.resend(call).status, (Status.OK, Status.RETRY_UNCACHED_REP) if ran else (Status.OK,))
                    self.assertEqual(c.call([PUTROOTFH()], slot=call.slot).status, Status.OK)

    @in_vm
    def test_workers(self):
        """RP-07: threads per connection, gone or reused after it; a compound that waits for the disk holds no other slot up."""
        def threads(pid): return len(os.listdir(f'/proc/{pid}/task'))
        with Server() as srv:
            for workers in None, 1, 8:
                with self.subTest(workers=workers):
                    if workers: srv.restart(workers=workers)
                    else:  # the default is barge's own: no argument
                        srv.kill()
                        with open(srv.state / 'log', 'ab') as log:
                            srv.proc = subprocess.Popen([srv.binary, str(srv.port), srv.export], cwd=srv.state, stdout=log, stderr=log,
                                                        env=dict(os.environ, BARGE_EXPORTS='0'))
                        srv.wait_log('] barge: NFSv4', 2)
                    pid, clients = srv.proc.pid, []
                    alone = quiet(lambda: threads(pid))
                    for n in 1, 2, 3:
                        clients.append(srv.client(mount=False))
                        want, end = alone + n * ((workers or 4) + 1), time.monotonic() + 10  # and the one that waits for them
                        while threads(pid) < want and time.monotonic() < end: time.sleep(0.01)
                        self.assertEqual(quiet(lambda: threads(pid), 0.05), want)
                    closed = srv.log.count('connection closed')
                    for c in clients: c.disconnect()
                    srv.wait_log('connection closed', closed + 3)
                    clients = [srv.client(mount=False) for _ in range(3)]
                    self.assertLessEqual(quiet(lambda: threads(pid)), alone + 3 * ((workers or 4) + 1))
        with small_disk() as disk, Server(exports=f'{disk} *(rw)\n') as srv:
            (disk / 'f').write_bytes(b'old')
            c = srv.client()
            fh = c.walk(f'{disk}/f')
            subprocess.run(['fsfreeze', '-f', disk], check=True)
            try:
                seen = srv.log.count('PUTFH "')
                call = c.start([PUTFH(fh), WRITE(b'new')], slot=1)
                srv.wait_log('PUTFH "', seen + 1)
                for _ in range(8): self.assertEqual(c.call([PUTFH(fh), READ(ANON, 0, 3)], timeout=2).ok().value.data, b'old')
                with self.assertRaises(TimeoutError): c.finish(call, 0.1)
            finally: subprocess.run(['fsfreeze', '-u', disk], check=True)
            c.finish(call).ok()

    def test_a_stalled_client_holds_up_no_other(self):
        """RP-08: one client stops reading its replies, or stops in the middle of its requests; another is answered."""
        for how in 'reading', 'reading long replies', 'writing', 'writing long requests':
            if how == 'writing long requests' and not linux: continue  # needs a second address
            with self.subTest(stopped=how), Server() as srv:
                (srv.export / 'big').write_bytes(bytes(2 * MIB))
                a, b = srv.client(), srv.client(source='127.0.0.2' if linux else None)
                if how == 'reading': self.stalled(srv, a, 8)
                elif how == 'reading long replies': self.stalled(srv, a, 8, GETFH())  # not by sendfile
                else:
                    size, sent = (200, 20) if how == 'writing' else (MIB, 100 * KIB)
                    for _ in range(8): a.connect().sock.sendall(u32(0x80000000 | size) + bytes(sent))
                    srv.wait_log('connection from', 10)
                try:
                    for _ in range(50): b.call([PUTROOTFH()], timeout=1).ok()
                except TimeoutError: self.fail('another client got no answer in 1 s')

    def test_a_shared_buffer_is_not_kept(self):
        """RP-15: who holds a shared buffer and moves no byte for 10 to 30 s is cut off; who is slow, or holds none, is not."""
        with Server() as srv:
            (srv.export / 'big').write_bytes(bytes(2 * MIB))
            c = srv.client()
            f = c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o644})
            half, slow = c.connect(), c.connect()
            half.sock.sendall(u32(0x80000000 | MIB) + bytes(100 * KIB))
            unread, _, _ = self.stalled(srv, c, 4)
            unread_long, _, _ = self.stalled(srv, srv.client(), 4, GETFH())
            write = c.start([PUTFH(f.fh), WRITE(b'x' * 60000, f.stateid)], slot=9, conn=(held := Held()))
            for at in range(0, len(held.data), 5000):
                slow.sock.sendall(held.data[at:at + 5000])
                time.sleep(1)
            write.conn = slow
            self.assertEqual(c.finish(write).ok().value.count, 60000)
            with self.assertRaises(ConnectionError): half.wait(0, 1)
            srv.wait_log('no byte of a reply left', timeout=30)
            self.assertLess(len(unread_long.drain()), 4)
            self.assertEqual(len(unread.drain(4)), 4)

    test_a_shared_buffer_is_not_kept.first = True  # it takes 25 s

    def test_keepalive(self):
        """RP-16: barge probes a connection that is silent, so that one whose client vanished ends."""
        if not linux: self.skipTest('/proc/net/tcp shows the timer')
        with Server() as srv:
            c = srv.client()
            here, there = (f'0100007F:{n:04X}' for n in (srv.port, c.conn.sock.getsockname()[1]))
            def timer():
                rows = (x.split() for x in Path('/proc/net/tcp').read_text().splitlines()[1:])
                return next(x[5] for x in rows if x[1:3] == [here, there]).split(':')
            end = time.monotonic() + 5
            while (now := timer())[0] == '01' and time.monotonic() < end: time.sleep(0.01)  # the last reply is not acknowledged yet
            self.assertEqual(now[0], '02')
            self.assertLessEqual(int(now[1], 16), 300 * os.sysconf('SC_CLK_TCK'))

    def test_special_files(self):
        """RP-09: READ of, and COPY from, a FIFO, a socket or a device is refused at once and blocks no worker."""
        kinds = {'fifo': lambda p: os.mkfifo(p, 0o666)}  # a Mac-hosted barge has no handle for the others
        if linux: kinds |= {'socket': lambda p: os.mknod(p, stat.S_IFSOCK | 0o666)}
        if vm: kinds |= {'chr': lambda p: os.mknod(p, stat.S_IFCHR | 0o666, os.makedev(1, 5)),
                         'blk': lambda p: os.mknod(p, stat.S_IFBLK | 0o666, os.stat('/ext4').st_dev)}
        for (kind, make), op in itertools.product(kinds.items(), (Op.READ, Op.COPY)):
            with self.subTest(kind=kind, op=op.name), Server() as srv:
                make(srv.export / 'special')
                c, other = srv.client(), srv.client()
                fh = c.walk('special')
                if op == Op.READ: ops = [PUTFH(fh), READ(ANON, 0, 10)]
                else:
                    g = c.open('g', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o644})
                    ops = [PUTFH(fh), SAVEFH(), PUTFH(g.fh), COPY(ANON, g.stateid, 0, 0, 10)]
                got, end = [], time.monotonic() + 0.6
                def answer(who, call, timeout):
                    try: got.append(who.finish(call, timeout).status.name)
                    except (ConnectionError, TimeoutError) as e: got.append(type(e).__name__)
                for call in [c.start(ops, slot=slot) for slot in range(4)]: answer(c, call, max(0.05, end - time.monotonic()))
                answer(other, other.start([PUTROOTFH()]), 0.5)
                self.assertEqual(got, ['WRONG_TYPE'] * 4 + ['OK'])

    def test_large_compounds(self):
        """RP-11: "63 files per compound"; 256 operations run, 257 do not; a missing file ends the compound where it is."""
        with Server() as srv:
            c = srv.client()
            data = {f'f{i}': bytes([i]) * (1000 + i) for i in range(63)}
            for n, d in data.items(): (srv.export / n).write_bytes(d)
            def batch(names):
                return [PUTFH(c.root), SAVEFH(), *(op for n in names for op in (OPEN(n), READ(CURRENT, 0, 2000), CLOSE(), RESTOREFH()))]
            r = c.call(batch(data)).ok()
            self.assertEqual([x.value.data for x in r if x.op == Op.READ], list(data.values()))
            self.assertEqual(len(c.call(batch(data) + [GETFH()]).ok()), 255)  # and SEQUENCE
            r = c.call([PUTFH(c.root), CREATE('made'), *[GETFH()] * 254])
            self.assertEqual(r[0][:2], (Op.SEQUENCE, Status.TOO_MANY_OPS))
            self.assertFalse((srv.export / 'made').exists())
            r = c.call(batch(['f1', 'absent', 'f2']))
            self.assertEqual((len(r), r[-1][:2], r.get(Op.READ).data), (7, (Op.OPEN, Status.NOENT), data['f1']))

    def test_current_stateid(self):
        """RP-12: the current stateid follows OPEN, and goes with the current filehandle (RFC 8881 16.2.3.1.2)."""
        with Server() as srv:
            for n in 'fg': (srv.export / n).write_bytes(n.encode())
            c = srv.client()
            root, other = c.root, c.walk('g')
            read = READ(CURRENT, 0, 9)
            r = c.at(root, OPEN('f'), read, CLOSE()).ok()
            self.assertEqual(r.get(Op.READ).data, b'f')
            for name, ops, status in (
                    ('none set', [read], Status.BAD_STATEID),
                    ('PUTFH', [OPEN('f'), PUTFH(other), read], Status.BAD_STATEID),
                    ('LOOKUP', [OPEN('f'), PUTROOTFH(), LOOKUP('f'), read], Status.BAD_STATEID),
                    ('CLOSE', [OPEN('f'), CLOSE(), read], Status.BAD_STATEID),
                    ('RESTOREFH of a handle saved without one', [LOOKUP('f'), SAVEFH(), PUTFH(root), OPEN('f'), RESTOREFH(), read], Status.BAD_STATEID),
                    ('SAVEFH, RESTOREFH', [OPEN('f'), SAVEFH(), PUTFH(other), RESTOREFH(), read], Status.OK)):
                with self.subTest(name): self.assertEqual(c.at(root, *ops)[-1][:2], (Op.READ, status))

    def test_reply_too_big(self):
        """RP-13: "Batch too big", by any operation, however little room is left; the connection and the slot go on."""
        limit = MIB + 4 * KIB
        with Server() as srv:
            (srv.export / 'f').write_bytes(bytes(MIB))
            for i in range(20): (srv.export / f'd/{i}').parent.mkdir(exist_ok=True); (srv.export / f'd/{i}').touch()
            c = srv.client()
            fh, d = c.walk('f'), c.walk('d')
            r = c.at(fh, *[READ(ANON, 0, 26500)] * 45)
            self.assertEqual(([x.status for x in r[1:]], {len(x.value.data) for x in r[1:-1]}),
                             ([Status.OK] * 39 + [Status.REP_TOO_BIG], {26500}))
            c.call([]).ok()
            # two READs that leave so many bytes for the results after them; the RPC header is 24 bytes
            fixed = 24 + len(c.at(fh, READ(ANON, 0, 4), READ(ANON, 0, 4), SAVEFH()).ok().raw) - 8 - 8
            def fill(left): return [PUTFH(fh), READ(ANON, 0, 8 * KIB), READ(ANON, 0, limit - fixed - 8 * KIB - left)]
            for op in GETATTR(), READDIR(maxcount=4096), READ(ANON, 0, 300):
                with self.row(srv, c, op=Op(int.from_bytes(op[:4])).name):
                    r = c.call([PUTFH(d), SAVEFH(), *fill(200), RESTOREFH(), op] if op[:4] == u32(Op.READDIR) else [*fill(200), op, SAVEFH()])
                    self.assertEqual((r[-1].op, {x.status for x in r[:-1]}, r.status), (int.from_bytes(op[:4]), {Status.OK}, Status.REP_TOO_BIG))
            create = [PUTROOTFH(), OPEN('too-big', create=GUARDED)]
            for cached, size, status in ((False, limit, Status.REP_TOO_BIG), (True, 4096 + 24, Status.REP_TOO_BIG_TO_CACHE)):
                r = c.call([PUTFH(fh), READ(ANON, 0, size // 2), READ(ANON, 0, size - fixed - size // 2 - 40), *create], cachethis=cached)
                self.assertEqual((r[-1].op, r.status), (Op.OPEN, status))
                self.assertFalse((srv.export / 'too-big').exists())
                if cached: self.assertEqual(c.resend().raw, r.raw)
            for left in range(56, -21, -4):
                with self.row(srv, c, left=left): self.assertIn(c.call([*fill(left), GETFH(), SAVEFH()]).status, (Status.OK, Status.REP_TOO_BIG))
            r = c.at(fh, READ(ANON, 0, 8000), GETFH(), cachethis=True)
            self.assertEqual([x.status for x in r], [Status.OK, Status.REP_TOO_BIG_TO_CACHE])
            self.assertEqual(c.resend().raw, r.raw)
            c.call([]).ok()

    def test_short_file_on_a_small_session(self):
        """RP-17: a READ in mid-compound, or one to be cached, takes room for the bytes the file has, not for the count."""
        with Server() as srv:
            for name, size in (('f', 1), ('full', 8 * KIB)): (srv.export / name).write_bytes(b'x' * size)
            c = srv.client(mount=False).mount(fore=Channel(response=64 * KIB))
            for name, size in (('f', 1), ('full', 8 * KIB)):
                r = c.at(c.walk(name), READ(ANON, 0, MIB), GETFH()).ok().get(Op.READ)
                self.assertEqual((r.data, r.eof), (b'x' * size, True), name)
            self.assertEqual(c.at(c.walk('f'), READ(ANON, 0, MIB), cachethis=True).ok().value.data, b'x')

    def test_session_response_size(self):
        """RP-14: no reply is longer than the ca_maxresponsesize of its session (RFC 8881 18.36.3)."""
        with Server() as srv:
            (srv.export / 'f').write_bytes(bytes(MIB))
            for size, reads in ((MIB + 4 * KIB, (1000000, MIB)), (MIB + 4 * KIB, (MIB, 3960, 4)), (64 * KIB, (MIB,)), (64 * KIB, (40 * KIB, 40 * KIB, 4))):
                with self.subTest(session=size, reads=reads):
                    c = srv.client(mount=False).mount(fore=Channel(response=size))
                    r = c.at(c.walk('f'), *(READ(ANON, 0, n) for n in reads))
                    self.assertLessEqual(24 + len(r.raw), size)


class WritePath(Wire):
    def tree(self, srv):
        """Every name, type, mode, time and content below the export."""
        return {str(p.relative_to(srv.export)): (s.st_mode, s.st_size, s.st_mtime_ns, s.st_nlink, p.read_bytes() if stat.S_ISREG(s.st_mode) else b'')
                for p in sorted(srv.export.rglob('*')) for s in [p.lstat()]}

    def test_read_only(self):
        """WP-01: every operation that changes something answers ROFS on a read-only export, and rw may turn ro over a restart."""
        for ro in dict(writable=0), dict(exports='{export} *(ro)\n'):
            with self.subTest(**ro), Server(exports='{export} *(rw)\n' if 'exports' in ro else None) as srv:
                c = srv.client()
                f = c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o644})
                c.write(f, b'data')
                c.open('g', SHARE_READ, create=UNCHECKED, attrs={'mode': 0o644})
                c.at(f.fh, OPENATTR(True), OPEN('attr', SHARE_BOTH, create=UNCHECKED), WRITE(b'value', CURRENT), CLOSE()).ok()
                before = self.tree(srv)
                srv.restart(**ro)
                c.reconnect().mount(complete=False)
                self.assertEqual(c.at(f.fh, OPEN(access=SHARE_BOTH, claim=CLAIM_PREVIOUS)).status, Status.ROFS)
                self.assertEqual(c.at(f.fh, WRITE(b'late', BYPASS)).status, Status.ROFS)
                sid = c.at(f.fh, OPEN(claim=CLAIM_PREVIOUS)).ok().value.stateid
                c.reclaim_complete()
                self.assertEqual(c.at(f.fh, READ(sid)).ok().value.data, b'data')
                root, g = c.root, c.walk('g')
                attr = c.at(f.fh, OPENATTR(), GETFH()).ok().value
                value = c.at(attr, LOOKUP('attr'), GETFH()).ok().value
                for name, ops in {
                        'WRITE': [PUTFH(f.fh), WRITE(b'x', sid)], 'WRITE anonymous': [PUTFH(f.fh), WRITE(b'x')],
                        'COMMIT': [PUTFH(f.fh), COMMIT()], 'CREATE dir': [PUTFH(root), CREATE('new')],
                        'CREATE link': [PUTFH(root), CREATE('new', Ftype.LNK, target='f')], 'REMOVE': [PUTFH(root), REMOVE('f')],
                        'RENAME': [PUTFH(root), SAVEFH(), RENAME('f', 'new')], 'LINK': [PUTFH(f.fh), SAVEFH(), PUTFH(root), LINK('new')],
                        'SETATTR size': [PUTFH(f.fh), SETATTR({'size': 0})], 'SETATTR mode': [PUTFH(f.fh), SETATTR({'mode': 0o600})],
                        'COPY': [PUTFH(f.fh), SAVEFH(), PUTFH(g), COPY(sid, ANON)], 'CLONE': [PUTFH(f.fh), SAVEFH(), PUTFH(g), CLONE(sid, ANON)],
                        'ALLOCATE': [PUTFH(f.fh), ALLOCATE(sid, 0, 9)], 'DEALLOCATE': [PUTFH(f.fh), DEALLOCATE(sid, 0, 9)],
                        'OPEN write': [PUTFH(root), OPEN('f', SHARE_WRITE)], 'OPEN write by handle': [PUTFH(f.fh), OPEN(access=SHARE_WRITE, claim=CLAIM_FH)],
                        'OPEN create': [PUTFH(root), OPEN('new', create=UNCHECKED)],
                        'OPEN exclusive': [PUTFH(root), OPEN('new', create=EXCLUSIVE4_1)],
                        'attribute OPEN create': [PUTFH(attr), OPEN('new', SHARE_BOTH, create=UNCHECKED)],
                        'attribute WRITE': [PUTFH(value), WRITE(b'x')], 'attribute SETATTR': [PUTFH(value), SETATTR({'size': 0})],
                        'attribute REMOVE': [PUTFH(attr), REMOVE('attr')], 'attribute RENAME': [PUTFH(attr), SAVEFH(), RENAME('attr', 'new')]}.items():
                    with self.row(srv, c, op=name): self.assertEqual(c.call(ops).status, Status.ROFS)
                self.assertEqual(self.tree(srv), before)
                self.assertEqual(c.at(value, READ()).ok().value.data, b'value')

    def test_cross_export(self):
        """WP-03: RENAME and LINK between sibling exports, and between an export and one inside it, are XDEV both ways."""
        with Server(dirs=['a/in', 'b'], exports='{export}/a *(rw)\n{export}/a/in *(rw)\n{export}/b *(rw)\n') as srv:
            for d in 'a', 'a/in', 'b': (srv.export / d / 'f').write_text(d)
            c, before = srv.client(), self.tree(srv)
            for source, target in ('a', 'b'), ('b', 'a'), ('a', 'a/in'), ('a/in', 'a'):
                with self.subTest(source=source, target=target):
                    s, t = c.walk(source), c.walk(target)
                    for new in 'new', 'f': self.assertEqual(c.call([PUTFH(s), SAVEFH(), PUTFH(t), RENAME('f', new)]).status, Status.XDEV)
                    self.assertEqual(c.call([PUTFH(c.walk('f', s)), SAVEFH(), PUTFH(t), LINK('new')]).status, Status.XDEV)
            self.assertEqual(self.tree(srv), before)

    @in_vm
    def test_durability(self):
        """WP-04: DATA_SYNC4 and FILE_SYNC4 fsync before the reply, UNSTABLE4 starts writeback of its range, COMMIT fsyncs."""
        with Server() as srv:
            c = srv.client()
            f = c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o644})
            with strace(srv, '-y', '-e', 'trace=/^(pwrite|fsync|fdatasync|sync_file_range|arm_sync_file_range|send|write$|writev)') as traced:
                def run(op, *names):
                    traced()
                    value = c.at(f.fh, op).ok().value
                    lines = [s for s in traced() if any(n in s for n in names) or 'send' in s or 'socket:' in s or 'TCP:' in s]
                    return value, lines
                for how in DATA_SYNC, FILE_SYNC:
                    with self.subTest(stable=how):
                        value, lines = run(WRITE(b'abc', f.stateid, 0, how), 'pwrite', 'sync')
                        self.assertEqual(value.committed, FILE_SYNC)
                        self.assertRegex(' '.join(lines), r'(?s)pwrite.*(fsync|fdatasync)\(.*(send|write)')
                for offset in 0, 4 * GIB + 4096:
                    with self.subTest(unstable=offset):
                        value, lines = run(WRITE(b'x' * 5000, f.stateid, offset, UNSTABLE), 'pwrite', 'sync')
                        self.assertEqual(value.committed, UNSTABLE)
                        self.assertRegex(' '.join(lines), rf'sync_file_range\S*\(.*\b{offset}, 5000\b.*SYNC_FILE_RANGE_WRITE|'
                                                          rf'sync_file_range\S*\(.*SYNC_FILE_RANGE_WRITE, {offset}, 5000\)')
                        self.assertNotRegex(' '.join(lines), r'\b(fsync|fdatasync)\(')
                _, lines = run(COMMIT(4096, 100), 'sync')
                self.assertRegex(' '.join(lines), r'(?s)\b(fsync|fdatasync)\(.*(send|write)')

    @in_vm
    def test_full_disk(self):
        """WP-06: WRITE and COPY on a full filesystem are NOSPC and move the verifier; with room again the same open writes on."""
        with small_disk() as disk, Server(exports=f'{disk} *(rw)\n/ext4 *(rw)\n') as srv:
            (disk / 'ballast').write_bytes(bytes(2 * MIB))
            c = srv.client()
            root = c.walk(str(disk))
            f = c.open('f', SHARE_BOTH, start=root, create=UNCHECKED, attrs={'mode': 0o644})
            g = c.open('g', SHARE_BOTH, start=root, create=UNCHECKED, attrs={'mode': 0o644})
            verifier, end = c.write(g, bytes(MIB), 0, FILE_SYNC).verifier, 0
            while (r := c.at(f.fh, WRITE(os.urandom(MIB), f.stateid, end, UNSTABLE))).status == Status.OK and end < 32 * MIB: end += MIB
            self.assertEqual(r.status, Status.NOSPC)
            def fails(name, reply):
                nonlocal verifier
                with self.subTest(name):
                    self.assertEqual(reply.status, Status.NOSPC)
                    new = c.at(g.fh, COMMIT()).ok().value
                    self.assertEqual((new[:4], new[4:] == verifier[4:]), (verifier[:4], False))
                    verifier = new
            fails('WRITE', r)
            fails('stable WRITE', c.at(f.fh, WRITE(bytes(MIB), f.stateid, end + MIB, FILE_SYNC)))
            fails('COPY', self.pair(c, g, f, COPY(g.stateid, f.stateid, 0, end + 2 * MIB, MIB)))
            os.unlink(disk / 'ballast')
            os.sync()
            c.write(f, bytes(MIB), end)
            with tempfile.NamedTemporaryFile(dir='/ext4') as big:
                os.chmod(big.name, 0o666)
                r = c.at(c.walk(big.name), WRITE(b'x', ANON, 2**44))
                self.assertEqual((r.status, os.stat(big.name).st_size), (Status.FBIG, 0))

    def test_huge_offsets(self):
        """WP-07: an offset or size at the edge of 63 and 64 bits gets a status, and changes nothing."""
        too_big = {Status.FBIG, Status.INVAL}
        refused = too_big if linux else too_big | {Status.NOTSUPP}
        with Server() as srv:
            for n in 'fg': (srv.export / n).write_bytes(n.encode() * 10); (srv.export / n).chmod(0o666)
            c = srv.client()
            attr = c.at(c.walk('f'), OPENATTR(True), OPEN('attr', SHARE_BOTH, create=UNCHECKED), WRITE(b'value', CURRENT), CLOSE(), GETFH()).ok().value
            ops = {'WRITE': (too_big, lambda at, f, g: [PUTFH(f.fh), WRITE(b'abc', f.stateid, at)]),
                   'SETATTR size': (too_big, lambda at, f, g: [PUTFH(f.fh), SETATTR({'size': at}, f.stateid)]),
                   'COPY from': (None, lambda at, f, g: [PUTFH(f.fh), SAVEFH(), PUTFH(g.fh), COPY(f.stateid, g.stateid, at, 0, 5)]),
                   'COPY to': (too_big, lambda at, f, g: [PUTFH(f.fh), SAVEFH(), PUTFH(g.fh), COPY(f.stateid, g.stateid, 0, at, 5)]),
                   'CLONE from': (None, lambda at, f, g: [PUTFH(f.fh), SAVEFH(), PUTFH(g.fh), CLONE(f.stateid, g.stateid, at, 0, 5)]),
                   'CLONE to': (refused | {Status.NOTSUPP}, lambda at, f, g: [PUTFH(f.fh), SAVEFH(), PUTFH(g.fh), CLONE(f.stateid, g.stateid, 0, at, 5)]),
                   'ALLOCATE': (refused, lambda at, f, g: [PUTFH(f.fh), ALLOCATE(f.stateid, at, 5)]),
                   'ALLOCATE length': (refused | {Status.NOSPC}, lambda at, f, g: [PUTFH(f.fh), ALLOCATE(f.stateid, 0, at)]),
                   'DEALLOCATE': (None, lambda at, f, g: [PUTFH(f.fh), DEALLOCATE(f.stateid, at, 5)]),
                   'SEEK': ({Status.NXIO, Status.INVAL}, lambda at, f, g: [PUTFH(f.fh), SEEK(f.stateid, at)]),
                   'READ_PLUS': (None, lambda at, f, g: [PUTFH(f.fh), READ_PLUS(f.stateid, at, 10)]),
                   'attribute WRITE': (too_big, lambda at, f, g: [PUTFH(attr), WRITE(b'abc', ANON, at)]),
                   'attribute SETATTR size': (too_big, lambda at, f, g: [PUTFH(attr), SETATTR({'size': at})])}
            for name, (allowed, make) in ops.items():
                for at in 2**63 - 1, 2**63, 2**64 - 1:
                    with self.row(srv, c, op=name, at=hex(at)):
                        try:
                            r = c.call(make(at, c.open('f', SHARE_BOTH), c.open('g', SHARE_BOTH)))
                            if allowed: self.assertIn(r.status, allowed)
                        finally:
                            for n in 'fg':
                                now = os.stat(srv.export / n).st_size
                                os.truncate(srv.export / n, 10)
                                self.assertEqual((now, (srv.export / n).read_bytes()), (10, n.encode() * 10))
            self.assertEqual(c.at(attr, READ()).ok().value.data, b'value')

    @in_vm
    def test_write_verifier(self):
        """WP-08: a failed sync moves the low half of the verifier, success, DELAY and STALE do not, a restart moves the boot half."""
        with Server() as srv:
            (srv.export / 'held').write_bytes(b'x' * 10)
            c, holder = srv.client(), srv.client()
            f = c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o644})
            g = c.open('g', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o644})
            first = c.write(f, b'data', 0, UNSTABLE).verifier
            def verifier(): return c.at(f.fh, COMMIT()).ok().value
            self.assertEqual(verifier(), first)
            with strace(srv, '-e', 'trace=fsync,fdatasync', '-e', 'inject=fsync,fdatasync:error=EIO'):
                self.assertEqual(c.at(f.fh, COMMIT()).status, Status.IO)
            moved = verifier()
            self.assertEqual((moved[:4], moved[4:] != first[4:]), (first[:4], True))
            with strace(srv, '-e', 'trace=copy_file_range', '-e', 'inject=copy_file_range:error=ESTALE'):
                self.assertEqual(self.pair(c, f, g, COPY(f.stateid, g.stateid)).status, Status.STALE)
            self.assertEqual(verifier(), moved, 'after STALE')
            held = holder.open('held')
            self.assertEqual(c.at(held.fh, WRITE(b'new')).status, Status.DELAY)
            holder.at(held.fh, DELEGRETURN(held.delegation.stateid)).ok()
            self.assertEqual(verifier(), moved, 'after DELAY')
            fh, boots = f.fh, [moved[:4]]
            for _ in range(4):
                srv.restart()
                c.reconnect().mount()
                boots.append(c.at(fh, COMMIT()).ok().value[:4])
            self.assertEqual(len(set(boots)), 5, f'five boots, the verifiers {[b.hex() for b in boots]}')

    def test_open_create_modes(self):
        """WP-10, WP-11: GUARDED4 and UNCHECKED4 on a new and an existing file, and on one another client denies writing."""
        with Server() as srv:
            a, c = srv.client(), srv.client()
            path = srv.export / 'f'
            f = c.open('f', SHARE_BOTH, create=GUARDED, attrs={'mode': 0o640})
            self.assertEqual((f.attrset, stat.S_IMODE(path.stat().st_mode)), ({'mode'}, 0o640))
            c.write(f, b'content')
            c.close(f)
            with self.assertRaises(NfsError) as e: c.open('f', SHARE_BOTH, create=GUARDED, attrs={'mode': 0o600, 'size': 0})
            self.assertEqual((e.exception.status, path.read_bytes()), (Status.EXIST, b'content'))
            c.close(c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o600}))
            self.assertEqual((path.read_bytes(), stat.S_IMODE(path.stat().st_mode)), (b'content', 0o640))
            held = a.open('f', SHARE_BOTH, DENY_WRITE)
            with self.assertRaises(NfsError) as e: c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'size': 0})
            with self.subTest('WP-11'): self.assertEqual((e.exception.status, path.read_bytes()), (Status.SHARE_DENIED, b'content'))
            a.close(held)
            f = c.open('f', SHARE_BOTH, create=UNCHECKED, attrs={'mode': 0o600, 'size': 0})
            self.assertEqual((f.attrset, path.read_bytes(), stat.S_IMODE(path.stat().st_mode)), ({'size'}, b'', 0o640))

    @in_vm
    @unittest.skipUnless(shutil.which('strace'), 'strace')
    def test_killed_in_an_exclusive_create(self):
        """WP-17: barge killed as it stores the verifier: no file is left that would refuse the client's repeated OPEN."""
        with Server() as srv:
            c = srv.client()
            c.call([]).ok()
            with strace(srv, '-e', 'trace=utimensat', '-e', 'inject=utimensat:signal=KILL'), self.assertRaises((ConnectionError, TimeoutError)):
                c.open('f', SHARE_BOTH, create=EXCLUSIVE4_1, attrs={'mode': 0o600})
            srv.proc.wait(10)
            self.assertEqual(os.listdir(srv.export), [])

    def test_modes_are_not_masked(self):
        """WP-15: under umask 077, what is made has the mode asked, or the attrset does not claim it."""
        old = os.umask(0o077)
        try:
            for squash in [0, '1000:1000'] if vm else [0]:
                with Server(squash=squash) as srv:
                    srv.export.chmod(0o777)
                    c = srv.client()
                    for mode in 0, 0o644, 0o666, 0o777, 0o2775, 0o1777:
                        if mode == 0 and os.geteuid(): continue  # barge could not open what it made
                        for how in ('dir', UNCHECKED, EXCLUSIVE4_1) if mode < 0o1000 else ('dir',):
                            with self.subTest(squash=squash, mode=oct(mode), how=how):
                                n = f'{mode:o}-{how}'
                                if how == 'dir': attrset = c.at(c.root, CREATE(n, attrs={'mode': mode})).ok().value.attrset
                                else: attrset = c.open(n, SHARE_BOTH, create=how, attrs={'mode': mode}).attrset
                                got = stat.S_IMODE((srv.export / n).stat().st_mode)
                                self.assertTrue(got == mode or mode >= 0o1000 and 'mode' not in attrset, f'{got:o}, attrset {attrset}')
        finally: os.umask(old)

    def test_create_types(self):
        """WP-16: CREATE makes directories and symbolic links, nothing else and nothing twice."""
        with Server() as srv:
            c = srv.client()
            d = c.at(c.root, CREATE('dir', attrs={'mode': 0o750}), GETFH()).ok()
            self.assertEqual((d.value, stat.S_IMODE((srv.export / 'dir').stat().st_mode)), (c.walk('dir'), 0o750))
            d = c.at(c.root, CREATE('link', Ftype.LNK, target='no/where'), GETFH()).ok()
            self.assertEqual((d.value, os.readlink(srv.export / 'link')), (c.walk('link'), 'no/where'))
            for kind in Ftype.REG, Ftype.BLK, Ftype.CHR, Ftype.SOCK, Ftype.FIFO, 99:
                with self.row(srv, c, type=kind): self.assertEqual(c.at(c.root, CREATE('new', kind)).status, Status.BADTYPE)
            for n, kind in itertools.product(('dir', 'link'), (Ftype.DIR, Ftype.LNK)):
                with self.subTest(name=n, type=kind): self.assertEqual(c.at(c.root, CREATE(n, kind, target='x')).status, Status.EXIST)
            self.assertEqual((sorted(os.listdir(srv.export)), os.readlink(srv.export / 'link')), (['dir', 'link'], 'no/where'))


@contextlib.contextmanager
def two_disks():
    """A barge with an export on the scratch filesystem and one on btrfs: (server, client, {name: root handle}, {name: path})."""
    with tempfile.TemporaryDirectory(dir='/btrfs') as d:
        os.chmod(d, 0o755)
        with Server(dirs=['x'], exports=f'{{export}}/x *(rw)\n{d} *(rw)\n') as srv:
            c, at = srv.client(), {'ext4': srv.export / 'x', 'btrfs': Path(d)}
            yield srv, c, {n: c.walk(str(p)) for n, p in at.items()}, at


class Extras(Wire):
    def test_copy(self):
        """NX-01, NX-05: COPY caps at 4 MiB, a loop copies all, on one filesystem and across two; stateids; one run per request."""
        data = os.urandom(9 * MIB)
        with (two_disks() if vm else contextlib.nullcontext()) as disks, contextlib.ExitStack() as stack:
            if disks: srv, c, roots, paths = disks
            else:
                srv = stack.enter_context(Server())
                c, paths = srv.client(), {'mac': srv.export}
                roots = {'mac': c.root}
            source = next(iter(paths))
            (paths[source] / 'f').write_bytes(data)
            f = c.open('f', start=roots[source])
            for n, root in roots.items():
                with self.subTest(target=n):
                    g = c.open('g', SHARE_BOTH, start=root, create=UNCHECKED, attrs={'mode': 0o644})
                    for count, copied in (0, 4 * MIB), (4 * MIB - 1, 4 * MIB - 1), (4 * MIB + 1, 4 * MIB):
                        r = self.pair(c, f, g, COPY(f.stateid, g.stateid, 0, 0, count), COMMIT()).ok()
                        self.assertEqual((r.get(Op.COPY).count, r.get(Op.COPY).committed, r.get(Op.COPY).verifier), (copied, UNSTABLE, r.value))
                    done = 0
                    while done < len(data):
                        done += self.pair(c, f, g, COPY(f.stateid, g.stateid, done, done + 12345, len(data) - done)).ok().value.count
                    self.assertTrue((paths[n] / 'g').read_bytes()[12345:] == data)
            for offset, count in (len(data) + 1, 0), (len(data) + 1, 1), (len(data) - 10, 11):
                with self.subTest('past the end of the source (RFC 7862 15.2.3)', offset=offset - len(data), count=count):
                    self.assertEqual(self.pair(c, f, g, COPY(f.stateid, g.stateid, offset, 0, count)).status, Status.INVAL)
            # NX-05
            other = srv.client()
            theirs = other.open('g', SHARE_BOTH, start=root)
            reading = c.open('g', SHARE_READ, start=root, owner='reader')
            self.assertEqual(self.pair(c, f, g, COPY(f.stateid, reading.stateid)).status, Status.OPENMODE)
            self.assertEqual(self.pair(c, f, g, COPY(f.stateid, theirs.stateid)).status, Status.BAD_STATEID)
            r = c.call([PUTFH(f.fh), SAVEFH(), PUTFH(g.fh), COPY(f.stateid, g.stateid, 0, 0, 5)], cachethis=True).ok()
            target = paths[n] / 'g'
            with open(target, 'r+b') as t: t.write(b'later')
            self.assertEqual((c.resend().raw, target.read_bytes()[:5]), (r.raw, b'later'))
            if linux:
                os.unlink(paths[source] / 'f')
                self.assertEqual(self.pair(c, f, g, COPY(f.stateid, g.stateid, 0, 0, 5)).ok().value.count, 5)
                self.assertEqual(target.read_bytes()[:5], data[:5])

    @unittest.skipUnless(linux, 'APFS makes holes when it likes')
    def test_sparse(self):
        """NX-06, NX-09: SEEK and READ_PLUS over hole, data, hole, data, hole; on wholly sparse and empty files."""
        size, runs = 5 * MIB, [(MIB, 2 * MIB), (3 * MIB, 4 * MIB)]
        with (two_disks() if vm else contextlib.nullcontext()) as disks, contextlib.ExitStack() as stack:
            srv, c, roots, paths = disks or (srv := stack.enter_context(Server()), srv.client(), {'mac': None}, {'mac': srv.export})
            for n, path in paths.items():
                with open(path / 'f', 'wb') as out:
                    for a, b in runs: out.seek(a); out.write(b'd' * (b - a))
                    out.truncate(size)
                (path / 'empty').touch()
                with open(path / 'sparse', 'wb') as out: out.truncate(size)
                f, empty, sparse = (c.open(x, start=roots[n]) for x in ('f', 'empty', 'sparse'))
                def seek(file, at, hole):
                    r = c.at(file.fh, SEEK(file.stateid, at, hole))
                    return (r.value.eof, r.value.offset) if r.status == Status.OK else r.status.name
                for at, data, hole in ((0, MIB, 0), (5, MIB, 5), (MIB, MIB, 2 * MIB), (MIB + 7, MIB + 7, 2 * MIB), (2 * MIB, 3 * MIB, 2 * MIB),
                                       (4 * MIB - 1, 4 * MIB - 1, 4 * MIB), (4 * MIB, None, 4 * MIB), (size - 1, None, size - 1)):
                    with self.subTest('SEEK', on=n, at=at):
                        self.assertEqual((seek(f, at, False), seek(f, at, True)), ((True, size) if data is None else (False, data), (False, hole)))
                with self.subTest('SEEK in empty and sparse files', on=n):
                    self.assertEqual([seek(f, size + 1, h) for h in (False, True)], ['NXIO'] * 2)
                    self.assertEqual([seek(sparse, 0, h) for h in (False, True)], [(True, size), (False, 0)])
                    self.assertTrue(all(seek(empty, 0, h) in ('NXIO', (True, 0)) for h in (False, True)))
                small = srv.client(mount=False).mount(fore=Channel(response=64 * KIB))
                for client in c, small:
                    with self.subTest('READ_PLUS', on=n, response=client is c and MIB or 64 * KIB):
                        def plus(at, count, fh=f.fh):
                            r = client.at(fh, READ_PLUS(ANON, at, count)).ok()
                            self.assertLessEqual(24 + len(r.raw), MIB + 4 * KIB if client is c else 64 * KIB)
                            (segment,) = r.value.contents or [(at, b'')]
                            return segment, r.value.eof
                        for at, count, want in ((MIB + 5, 10, ((MIB + 5, b'd' * 10), False)), (2 * MIB - 3, 10, ((2 * MIB - 3, b'ddd'), False)),
                                                (5, 10, ((5, 10), False)), (MIB - 3, 10, ((MIB - 3, 3), False)),
                                                (size - 5, 5, ((size - 5, 5), True)), (size - 5, 4, ((size - 5, 4), False)),
                                                (size - 5, 10, ((size - 5, 5), True)), (size, 10, ((size, b''), True))):
                            self.assertEqual(plus(at, count), want)
                        self.assertEqual(plus(0, 10, empty.fh), ((0, b''), True))
                        built, eof = bytearray(), False
                        while not eof:
                            (at, piece), eof = plus(len(built), MIB)
                            self.assertEqual(at, len(built))
                            built += bytes(piece) if isinstance(piece, int) else piece
                        self.assertTrue(bytes(built) == (path / 'f').read_bytes())

    @in_vm
    def test_allocate(self):
        """NX-07: ALLOCATE grows the file and its blocks, DEALLOCATE zeroes its range and frees the blocks; what they refuse."""
        with small_disk() as disk, Server(exports=f'{disk} *(rw)\n') as srv:
            c = srv.client()
            f = c.open('f', SHARE_BOTH, start=c.walk(str(disk)), create=UNCHECKED, attrs={'mode': 0o644})
            path, data = disk / 'f', os.urandom(MIB)
            c.write(f, data)
            old = path.stat()
            c.at(f.fh, ALLOCATE(f.stateid, 0, 2 * MIB)).ok()
            new = path.stat()
            self.assertEqual((new.st_size, path.read_bytes()), (2 * MIB, data + bytes(MIB)))
            self.assertGreaterEqual((new.st_blocks - old.st_blocks) * 512, MIB)
            for name, op, status in (('full', ALLOCATE(f.stateid, 0, 64 * MIB), Status.NOSPC), ('no length', ALLOCATE(f.stateid, 0, 0), Status.INVAL),
                                     ('no length', DEALLOCATE(f.stateid, 0, 0), Status.INVAL)):
                with self.subTest(name): self.assertEqual(c.at(f.fh, op).status, status)
            path.write_bytes(data)
            os.sync()
            old = path.stat()
            c.at(f.fh, DEALLOCATE(f.stateid, 1000, 512 * KIB)).ok()
            c.at(f.fh, DEALLOCATE(f.stateid, MIB - 10, MIB)).ok()
            want = bytearray(data)
            want[1000:1000 + 512 * KIB], want[-10:] = bytes(512 * KIB), bytes(10)
            self.assertTrue(path.read_bytes() == want)
            self.assertLessEqual((path.stat().st_blocks - old.st_blocks) * 512, -500 * KIB)
            reading = c.open('f', SHARE_READ, start=c.walk(str(disk)), owner='reader')
            for op in ALLOCATE, DEALLOCATE:
                with self.subTest(op.__name__): self.assertEqual(c.at(f.fh, op(reading.stateid, 0, 10)).status, Status.OPENMODE)

    @in_vm
    def test_clone(self):
        """NX-10: CLONE shares blocks on btrfs, is NOTSUPP on ext4 and XDEV between them."""
        with two_disks() as (srv, c, roots, paths):
            data, files = os.urandom(3 * 4096 + 100), {}
            for n, path in paths.items():
                (path / 'f').write_bytes(data)
                files[n] = c.open('f', start=roots[n]), c.open('g', SHARE_BOTH, start=roots[n], create=UNCHECKED, attrs={'mode': 0o644})
            os.sync()  # btrfs clones only what has been allocated
            (f, g), (x, y) = files['btrfs'], files['ext4']
            source, target = paths['btrfs'] / 'f', paths['btrfs'] / 'g'
            self.pair(c, f, g, CLONE(f.stateid, g.stateid)).ok()
            self.assertEqual(target.read_bytes(), data)
            c.write(g, b'changed')
            self.assertEqual((source.read_bytes(), target.read_bytes()), (data, b'changed' + data[7:]))
            self.pair(c, f, g, CLONE(f.stateid, g.stateid, 4096, 0, 4096)).ok()
            self.assertEqual(target.read_bytes(), data[4096:8192] + data[4096:])
            for name, source, target, how, status in (('ext4', x, y, (), Status.NOTSUPP), ('to ext4', f, y, (), Status.XDEV), ('to btrfs', x, g, (), Status.XDEV),
                                                      ('past the end', f, g, (0, 0, 4 * 4096), Status.INVAL),
                                                      ('from past the end', f, g, (4 * 4096, 0, 0), Status.INVAL)):
                with self.subTest(name): self.assertEqual(self.pair(c, source, target, CLONE(source.stateid, target.stateid, *how)).status, status)


class Service(Wire):
    initd = Path(__file__).resolve().parents[2] / 'nas/openrc/barge.initd'

    def init(self, conf, names):
        """What the init script sets these variables to, with this conf.d file."""
        with tempfile.NamedTemporaryFile('w', suffix='.confd') as f:
            f.write(''.join(f'{k}={v}\n' for k, v in conf.items()))
            f.flush()
            env = {k: v for k, v in os.environ.items() if not k.startswith('BARGE')} | {'BARGE_CONF': f.name}
            shown = '; '.join(f'printf "%s\\n" "${n}"' for n in names)
            env_exports = 'printenv BARGE_EXPORTS || echo unset'
            return subprocess.run(['sh', '-c', f'. "{self.initd}"; {shown}; {env_exports}'], env=env, check=True, capture_output=True,
                                  text=True).stdout.splitlines()

    def test_settings(self):
        """SV-03: each conf.d setting is barge's argument in the spec's order, and barge runs with it."""
        with Server(workers=3, slots=7, lease=33, writable=0, buffers=9, squash='12:34', verbose=1, delegations=0, clients='127.0.0.0/8,10.1.2.3') as srv:
            s = srv.settings
            conf = dict(BARGE_PORT=srv.port, BARGE_DIR=srv.export, BARGE_WORKERS=s['workers'], BARGE_SLOTS=s['slots'], BARGE_LEASE=s['lease'],
                        BARGE_WRITABLE=s['writable'], BARGE_BUFFERS=s['buffers'], BARGE_SQUASH=s['squash'], BARGE_LOG=s['verbose'],
                        BARGE_DELEGATIONS=s['delegations'], BARGE_CLIENTS=s['clients'])
            passed = [str(srv.port), str(srv.export), *(str(v) for k, v in s.items() if k != 'exports')]  # Server's own order, which starts it
            self.assertEqual(self.init(conf | {'BARGE_STATE': '/a/b'}, ['command_args', 'directory', 'output_log', 'error_log']),
                             [' '.join(passed), '/a/b', '/var/log/barge.log', '/var/log/barge.log', 'unset'])
            self.assertRegex(srv.log, rf'NFSv4\.1 and 4\.2 on \S*:{srv.port}, exporting "{srv.export}" read-only, .* 7 slots, 3 workers per '
                                      r'connection, 9 shared buffers, 33 s lease, read delegations off')
            self.assertRegex(srv.log, r'uid 12 gid 34')
            self.assertRegex(srv.log, r'clients: 127\.0\.0\.0/8, ?10\.1\.2\.3')
            srv.client(mount=False).exchange_id()
            srv.wait_log('COMPOUND')
        defaults = ['2049 /mnt/HD/HD_a2 4 64 90 1 0 501:1000 0 1 0', '/var/lib/barge']
        for value, exported in (None, 'unset'), ('', 'unset'), (0, '0'), ('/etc/x', '/etc/x'):
            with self.subTest(BARGE_EXPORTS=value):
                self.assertEqual(self.init({} if value is None else {'BARGE_EXPORTS': value}, ['command_args', 'directory']), [*defaults, exported])

    @unittest.skipUnless(linux, 'barge takes SIGUSR1 on Linux only')
    def test_log_toggle(self):
        """SV-06: SIGUSR1 turns the per-operation log on and off, delegations or not and under load, and nothing restarts."""
        for delegations in 1, 0:
            with self.subTest(delegations=delegations), Server(verbose=0, delegations=delegations) as srv:
                (srv.export / 'f').write_bytes(b'data')
                c, busy, stop = srv.client(), srv.client(), threading.Event()
                f, pid = c.open('f'), srv.proc.pid
                errors = []
                def load():
                    try:
                        while not stop.is_set(): busy.call([PUTROOTFH()]).ok()
                    except Exception as e: errors.append(e)
                self.assertNotIn('COMPOUND', srv.log)
                t = threading.Thread(target=load)
                t.start()
                try:
                    for _ in range(2):
                        seen = srv.log.count('COMPOUND')
                        srv.proc.send_signal(signal.SIGUSR1)
                        srv.wait_log('COMPOUND', seen + 10)
                        srv.proc.send_signal(signal.SIGUSR1)
                        quiet(lambda: srv.log.count('COMPOUND'))
                finally: stop.set(); t.join()
                self.assertEqual((errors, srv.proc.poll(), srv.proc.pid), ([], None, pid))
                self.assertEqual(c.at(f.fh, READ(f.stateid)).ok().value.data, b'data')
                self.assertEqual((c.call([]).sequence.flags, srv.log.count('no grace period') + srv.log.count('grace period ')), (0, 1))

    @in_vm
    def test_descriptor_limit(self):
        """SV-07: a soft limit under what the tables need goes to the hard one, and the log names it."""
        old = resource.getrlimit(resource.RLIMIT_NOFILE)
        with Server() as srv:
            try:
                for soft, hard, want in (1024, 4096, 4096), (1024, 1024, 1024), (3000, 4096, 3000):
                    with self.subTest(soft=soft, hard=hard):
                        srv.kill()
                        seen = len(srv.log)
                        resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard))
                        srv.start()
                        limits = Path(f'/proc/{srv.proc.pid}/limits')
                        quiet(lambda: len(srv.log), 0.05)
                        line = next(x for x in limits.read_text().splitlines() if x.startswith('Max open files')).split()
                        self.assertEqual(line[3:5], [str(want), str(hard)])
                        self.assertRegex(srv.log[seen:], rf'tables: \d+ clients, \d+ opens, \d+ delegations, \d+ locks, RLIMIT_NOFILE {want}/{hard}\b')
                        srv.client()
                        resource.setrlimit(resource.RLIMIT_NOFILE, old)
            finally: resource.setrlimit(resource.RLIMIT_NOFILE, old)


if __name__ == '__main__':
    unittest.main()
