"""Hostile input: a short fixed run of fuzz.py, and one test for each way it or a hand probe broke barge. HX in docs/qa/scenarios.md.

The same faults by offset, size and time are in WP-07, RP-03, NAM-07 and ATT-08, and the stalled readers and FIFOs in RP-08 and RP-09."""
import contextlib, os, resource, socket, stat, subprocess, sys, time, unittest
from unittest import mock
import nfs4
from fuzz import Fuzzer
from nfs4 import (ANON, BIND_CONN_TO_SESSION, CLOSE, COPY, CREATE, CREATE_SESSION, CURRENT, Channel, DESTROY_SESSION, EXCHANGE_ID, Ftype, GETFH, LOCK, LOCKU,
                  LOOKUP, OPEN, OPENATTR, Op, PUTFH, PUTROOTFH, RAW, READ, READDIR, READ_PLUS, REMOVE, RENAME, SAVEFH, SEQUENCE, SETATTR,
                  SHARE_BOTH, Server, Status, TO_EOF, UNCHECKED, WRITE, WRITE_LT, enc, u32)

linux = sys.platform == 'linux'


class Hostile(unittest.TestCase):
    @contextlib.contextmanager
    def case(self, srv, c, **params):
        """A subTest that fails when barge dies or hangs up on it; the next one gets a running server and a mounted client."""
        with self.subTest(**params):
            seen = len(srv.log)
            try:
                yield
                srv.client(mount=False).exchange_id()
            except (ConnectionError, TimeoutError) as e:
                with contextlib.suppress(subprocess.TimeoutExpired): srv.proc.wait(0.3)
                said = next((line for line in srv.log[seen:].splitlines() if 'panic: ' in line), None)
                why = f'barge died: {said}' if said or srv.proc.poll() is not None else f'{type(e).__name__}: {e}'
                srv.restart()
                c.reconnect().mount()
                self.fail(why)

    def test_fuzz(self):
        """HX-01: --seed 1 with one slow or noisy client and a second one that must be served after every case."""
        with Fuzzer(1) as f: findings = f.run(blocks=25)
        self.assertGreater(f.cases, 400)
        if findings: self.fail('\n'.join(findings))
    test_fuzz.first = True

    def test_no_session(self):
        """HX-02: READ_PLUS in a compound that has no session, or has just lost it, is answered (RFC 8881 2.10.6.4, 18.46.3)."""
        with Server() as srv:
            (srv.export / 'f').write_bytes(b'0123456789')
            for name, make in {'never had one': lambda c, f: [EXCHANGE_ID('other', bytes(8)), PUTFH(f), READ_PLUS(ANON, 0, 10)],
                               'destroyed': lambda c, f: [SEQUENCE(c.session, c.seqids[0] + 1), DESTROY_SESSION(c.session), PUTFH(f), READ_PLUS(ANON, 0, 10)],
                               'client restarted': lambda c, f: [SEQUENCE(c.session, c.seqids[0] + 1), EXCHANGE_ID(name, b'rebooted'), PUTFH(f), READ_PLUS(ANON, 0, 10)]}.items():
                c = srv.client(name)
                with self.case(srv, c, session=name): self.assertIsInstance(c.compound(make(c, c.walk('f'))).status, Status)

    def test_first_operation(self):
        """HX-03: what needs a session does nothing without one, whatever comes first (RFC 8881 2.10.6.4: NOT_ONLY_OP)."""
        with Server() as srv:
            (srv.export / 'g').touch()
            c = srv.client()
            for name, op in dict(REMOVE=REMOVE('g'), CREATE=CREATE('made'), SETATTR=SETATTR({'mode': 0o700})).items():
                with self.case(srv, c, op=name):
                    def now(): return os.listdir(srv.export), os.stat(srv.export).st_mode
                    before = now()
                    r = c.compound([EXCHANGE_ID('other', bytes(8)), PUTROOTFH(), op])
                    self.assertEqual(now(), before, 'it ran')
                    self.assertTrue(r.status)
            with self.case(srv, c, op='unknown'):
                self.assertIn(c.compound([RAW(0x10100)]).status, (Status.OP_ILLEGAL, Status.OP_NOT_IN_SESSION))

    def test_bitmaps(self):
        """HX-04: every bit set, in words barge knows and in words it does not."""
        ones = u32(4) + u32(2**32 - 1) * 4
        with Server() as srv:
            c = srv.client()
            for name, op, expected in (('GETATTR', RAW(Op.GETATTR, ones), Status.OK), ('READDIR', RAW(Op.READDIR, enc('hfww', 0, bytes(8), 4096, 4096) + ones), Status.OK),
                                       ('VERIFY', RAW(Op.VERIFY, ones + u32(0)), None), ('NVERIFY', RAW(Op.NVERIFY, ones + u32(0)), None),
                                       ('SETATTR', RAW(Op.SETATTR, enc('s', ANON) + ones + u32(0)), None), ('CREATE', RAW(Op.CREATE, enc('wn', 2, 'd') + ones + u32(0)), None)):
                with self.case(srv, c, op=name):
                    status = c.finish(c.start([PUTROOTFH(), op])).status if expected is None else self.raw_status(c, op)
                    if expected is None: self.assertNotIn(status, (Status.OK, Status.SERVERFAULT))
                    else: self.assertEqual(status, expected)
    def raw_status(self, c, op):
        """The status alone: nfs4.py does not know every attribute there is."""
        call = c.start([PUTROOTFH(), op])
        try: return c.finish(call).status
        except nfs4.XdrError: return Status.OK

    def test_unanswered(self):
        """HX-05: a request barge cannot serve gets an error, not a closed connection the client would send it again on."""
        spo = lambda how: enc('fowww', bytes(8), b'spo', 0, how, 0)  # noqa: E731
        channel = enc('wwwwwww', 0, 1 << 20, 1 << 20, 4096, 16, 8, 0)
        with Server() as srv:
            c = srv.client()
            new = srv.client(mount=False)
            new.exchange_id()
            gss = enc('hww', new.clientid, new.create_seqid, 0) + channel * 2 + enc('wwww', 0x40000000, 1, 6, 1) + enc('oo', b'h', b'h')
            for name, ops in {'tag of 5000 bytes': None, 'SP4_MACH_CRED': [RAW(Op.EXCHANGE_ID, spo(1) + bytes(8))],
                              'RPCSEC_GSS callbacks': [RAW(Op.CREATE_SESSION, gss)]}.items():
                with self.case(srv, c, request=name):
                    try: status = c.compound(ops).status if ops else c.call([PUTROOTFH()], tag=b't' * 5000).status
                    except nfs4.RpcError: continue
                    if ops: self.assertTrue(status)

    def test_attribute_handles(self):
        """HX-06: COPY to or from a named attribute never touches the file's own data, and a RENAME to its own name keeps it (RFC 8881 18.26.3)."""
        with Server() as srv:
            (srv.export / 'f').write_bytes(b'0123456789')
            (srv.export / 'g').write_bytes(b'abcdefghij')
            c = srv.client()
            f, g = c.open('f', SHARE_BOTH), c.open('g', SHARE_BOTH)
            a = c.at(f.fh, OPENATTR(True), OPEN('a', SHARE_BOTH, create=UNCHECKED), WRITE(b'value', CURRENT), GETFH()).ok()
            attr, sid = a.value, a.get(Op.OPEN).stateid
            for name, ops, holds in (('to', [PUTFH(g.fh), SAVEFH(), PUTFH(attr), COPY(g.stateid, sid, 0, 0, 5)], b'abcdefghij'),
                                     ('from', [PUTFH(attr), SAVEFH(), PUTFH(g.fh), COPY(sid, g.stateid, 0, 0, 5)], b'valuefghij')):
                with self.case(srv, c, copy=name):
                    r = c.call(ops)
                    self.assertEqual(((srv.export / 'f').read_bytes(), (srv.export / 'g').read_bytes()), (b'0123456789', b'abcdefghij' if r.status else holds))
                (srv.export / 'f').write_bytes(b'0123456789')
                (srv.export / 'g').write_bytes(b'abcdefghij')
            with self.case(srv, c, rename='onto itself'):
                c.at(f.fh, OPENATTR(), SAVEFH(), RENAME('a', 'a')).ok()
                self.assertEqual(c.at(f.fh, OPENATTR(), LOOKUP('a')).status, Status.OK)
            with self.case(srv, c, remove='a\\0b'):
                c.at(f.fh, OPENATTR(True), OPEN('b', SHARE_BOTH, create=UNCHECKED), CLOSE()).ok()
                self.assertTrue(c.at(f.fh, OPENATTR(), REMOVE(b'b\0c')).status)
                self.assertEqual(c.at(f.fh, OPENATTR(), LOOKUP('b')).status, Status.OK)

    def test_symlink_out_of_the_export(self):
        """HX-07: SETATTR of a symbolic link changes nothing outside the export."""
        with Server() as srv:
            (outside := srv.dir / 'outside').write_bytes(b'x')
            outside.chmod(0o600)
            (srv.export / 'link').symlink_to(outside)
            c = srv.client()
            link = c.walk('link')
            for attrs in {'mode': 0o777}, {'time_modify_set': 5}, {'size': 0}, {'owner': str(os.getuid())}:
                with self.case(srv, c, attrs=attrs):
                    def now(): return (st := os.stat(outside)).st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns
                    before = now()
                    c.at(link, SETATTR(attrs))
                    self.assertEqual(now(), before)

    def test_last_byte_lock(self):
        """HX-08: a lock on the last byte, from 2^64-1 to the end, is one LOCKU can free (RFC 8881 18.10.3)."""
        with Server() as srv:
            c = srv.client()
            f = c.open('f', SHARE_BOTH, create=UNCHECKED)
            r = c.at(f.fh, LOCK(WRITE_LT, TO_EOF, TO_EOF, f.stateid, owner='l'))
            if r.status: self.assertEqual(r.status, Status.INVAL)
            else:
                self.assertEqual(c.at(f.fh, LOCKU(TO_EOF, TO_EOF, r.value)).status, Status.OK)
                self.assertEqual(c.at(f.fh, CLOSE(f.stateid)).status, Status.OK)

    def test_out_of_descriptors(self):
        """HX-09: more connections than descriptors: those barge has are served, and new ones again once the others close."""
        plenty = subprocess.Popen
        def few(*args, **how): return plenty(*args, preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (100, 100)), **how)
        with mock.patch.object(nfs4.subprocess, 'Popen', few): srv = Server().__enter__()
        others = []
        def fate():
            with contextlib.suppress(subprocess.TimeoutExpired): return f'barge died ({srv.proc.wait(1)})'
            return 'barge lives'
        try:
            c = srv.client()
            for _ in range(120):
                with contextlib.suppress(OSError): others.append(socket.create_connection(c.address, 1))
            with contextlib.suppress(TimeoutError): srv.wait_log('connection from', 95, timeout=0.5)
            try: c.call([PUTROOTFH()]).ok()
            except OSError as e: self.fail(f'a connection that was there before is lost: {e}; {fate()}')
            for s in others: s.close()
            end = time.monotonic() + 5
            while True:
                try: srv.client(timeout=1).call([PUTROOTFH()]).ok(); break
                except OSError as e:
                    if srv.proc.poll() is not None or time.monotonic() > end: self.fail(f'no new connection: {e!r}; {fate()}')
                    time.sleep(0.05)
        finally:
            for s in others: s.close()
            srv.__exit__(None, None, None)

    @unittest.skipUnless(linux, 'delegations need Linux')
    def test_holder_that_stops_reading(self):
        """HX-10: a delegation's holder whose connection is full holds up the REMOVE that recalls it, but no other client."""
        with Server(buffers=16, lease=3) as srv:
            (srv.export / 'big').write_bytes(bytes(1 << 20))
            (srv.export / 'f').write_bytes(b'x')
            a, b, c = srv.client('a'), srv.client('b'), srv.client('c')
            big = a.walk('big')
            self.assertTrue(a.open('f').delegation)
            s = socket.socket()
            self.addCleanup(s.close)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            s.connect(a.address)
            def send(xid, *ops):
                one = b''.join(map(u32, [xid, 0, 2, 100003, 4, 1, 0, 0, 0, 0])) + enc('oww', b'', 2, len(ops)) + b''.join(ops)
                s.sendall(u32(len(one) | 1 << 31) + one)
            send(1, BIND_CONN_TO_SESSION(a.session, 3))
            for slot in 1, 2: send(1 + slot, SEQUENCE(a.session, 1, slot), PUTFH(big), READ(ANON, 0, 1 << 20))
            srv.wait_log('READ "/big"', 2)
            a.disconnect()  # the stalled connection is the only way to recall it
            b.start([PUTROOTFH(), REMOVE('f')])
            end = time.monotonic() + 0.5  # the REMOVE needs a moment to reach the recall
            try:
                while time.monotonic() < end: c.call([PUTROOTFH()], timeout=1).ok()
            except TimeoutError: self.fail('another client got no answer in 1 s')

    def test_invalid_arguments(self):
        """HX-13: what the RFC calls an error is not answered OK: RFC 8881 15.2, 18.16.3, 18.30.3, 18.36.3."""
        with Server() as srv:
            c, new = srv.client(), srv.client(mount=False)
            f = c.open('f', SHARE_BOTH, create=UNCHECKED)
            new.exchange_id()
            for name, want, ask in (('OPEN for no access', {Status.INVAL}, lambda: c.at(c.root, OPEN('f', 0))),
                                    ('OPEN for access 4', {Status.INVAL}, lambda: c.at(c.root, OPEN('f', 4))),
                                    ('operation 10044', {Status.OP_ILLEGAL}, lambda: c.at(f.fh, RAW(10044))),
                                    ('owner -1', {Status.INVAL, Status.BADOWNER}, lambda: c.at(f.fh, SETATTR({'owner': str(2**32 - 1)}))),
                                    ('session of 0-byte replies', {Status.TOOSMALL, Status.INVAL}, lambda: new.compound([CREATE_SESSION(new.clientid, new.create_seqid, fore=Channel(0, 0, 0, 0, 0, 0))]))):
                with self.case(srv, c, ask=name): self.assertIn(ask().status, want)

    @unittest.skipUnless(linux and os.geteuid() == 0, 'mknod needs root')
    def test_types(self):
        """HX-14: GETATTR names the type of a socket and of a device, and a device's numbers (RFC 8881 5.8.1.2, 5.8.2.32)."""
        with Server() as srv:
            c = srv.client()
            for kind, mode, dev in (Ftype.SOCK, stat.S_IFSOCK, (0, 0)), (Ftype.CHR, stat.S_IFCHR, (1, 5)), (Ftype.BLK, stat.S_IFBLK, (7, 3)), (Ftype.FIFO, stat.S_IFIFO, (0, 0)):
                with self.case(srv, c, kind=kind.name):
                    os.mknod(srv.export / kind.name, mode | 0o600, os.makedev(*dev))
                    got = c.getattr(c.walk(kind.name), 'type', 'rawdev')
                    self.assertEqual((got['type'], tuple(got['rawdev'])), (kind, dev))

    @unittest.skipUnless(linux and os.geteuid() == 0, 'needs a barge that runs as root')
    def test_root_without_mode_bits(self):
        """HX-12: root on an export that squashes nobody enters and lists a directory whose mode has no x or r, as on the server itself."""
        with Server() as srv:
            c = srv.client()
            for mode in 0o640, 0o000:
                with self.case(srv, c, mode=oct(mode)):
                    (srv.export / f'd{mode}').mkdir()
                    (srv.export / f'd{mode}/f').touch()
                    (srv.export / f'd{mode}').chmod(mode)
                    d = c.walk(f'd{mode}')
                    self.assertEqual((c.at(d, LOOKUP('f')).status, c.at(d, READDIR()).status), (Status.OK, Status.OK))


if __name__ == '__main__': unittest.main()
