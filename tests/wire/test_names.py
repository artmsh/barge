"""Mounts and exports, directories, attributes, handles, identities and named attributes over the wire: the MNT, DIR,
ATT, FH, ACC and NAM rows of docs/qa/scenarios.md."""
import ctypes, itertools, os, shutil, socket, struct, subprocess, sys, tempfile, threading, time, unittest
from contextlib import contextmanager
from pathlib import Path
from types import SimpleNamespace
from unittest import mock
from nfs4 import (ACCESS, ALLOCATE, ANON, ATTRS, BYPASS, CLONE, CLOSE, COPY, CREATE, CURRENT, Client, Cred, DEALLOCATE, DENY_READ,
                  DENY_WRITE, EXCLUSIVE4_1, Ftype, GETATTR, GETFH, GUARDED, LINK, LOCK, LOOKUP, LOOKUPP, NVERIFY, OPEN, OPENATTR, Op,
                  PUTFH, PUTROOTFH, RAW, READ, READDIR, READ_PLUS, REMOVE, RENAME, RpcError, SAVEFH, SECINFO, SECINFO_NO_NAME, SEEK,
                  SETATTR, SHARE_BOTH, SHARE_READ, SHARE_WRITE, Server, Status, UNCHECKED, WRITE, WRITE_LT, enc)

linux = sys.platform == 'linux'
vm = linux and os.geteuid() == 0 and socket.gethostname() == 'barge-vm'
needs_vm = unittest.skipUnless(vm, 'needs root in the throwaway guest (tools/vm)')
needs_linux = unittest.skipUnless(linux, 'a listed limit of a Mac-hosted barge')
SPECIAL = {'anonymous': ANON, 'bypass': BYPASS}


def scratch(path):
    """Servers started inside this context keep their export and state on that filesystem."""
    return mock.patch.object(tempfile, 'tempdir', path)

@contextmanager
def started(*args, **env):
    """barge with exactly these arguments, in a directory of its own (.dir, with a directory share in it), once it listens or
    has ended (.code)."""
    with tempfile.TemporaryDirectory(prefix='barge-') as d:
        (Path(d) / 'share').mkdir()
        environ = {k: v for k, v in os.environ.items() if k != 'BARGE_EXPORTS'} | env
        with open(Path(d) / 'log', 'wb') as log:
            proc = subprocess.Popen([Path(os.environ['BARGE']).resolve(), *map(str, args)], cwd=d, env=environ, stdout=log, stderr=log)
        try:
            end = time.monotonic() + 30
            while proc.poll() is None and '] barge: NFSv4' not in (Path(d) / 'log').read_text() and time.monotonic() < end:
                time.sleep(0.01)
            yield SimpleNamespace(dir=Path(d), code=proc.poll(), said=(Path(d) / 'log').read_text())
        finally:
            proc.kill()
            proc.wait()

def put(path, uid, gid, mode, data=b'data'):
    """A file, or with data None a directory, of this owner and mode."""
    if data is None: path.mkdir()
    else: path.write_bytes(data)
    os.chown(path, uid, gid)
    os.chmod(path, mode)
    return path

def attr(c, fh, name, value=None):
    """The handle of a named attribute, created with this value if one is given."""
    if value is not None:
        c.at(fh, OPENATTR(True), OPEN(name, SHARE_BOTH, create=UNCHECKED, attrs={'size': 0}), WRITE(value, CURRENT), CLOSE()).ok()
    return c.at(fh, OPENATTR(), LOOKUP(name), GETFH()).ok().value

def between(source, target, op):
    """COPY and CLONE take the source as the saved handle."""
    return [PUTFH(source), SAVEFH(), PUTFH(target), op]


class Case(unittest.TestCase):
    maxDiff = None

    @contextmanager
    def case(self, srv, c, **params):
        """A subTest whose failure shows the panic when the server died in it; the client then goes on with a new server."""
        with self.subTest(**params):
            try: yield
            except (ConnectionError, TimeoutError):
                try: code = srv.proc.wait(60)
                except subprocess.TimeoutExpired: raise AssertionError('barge closed the connection or did not answer') from None
                panic = [line for line in srv.log.splitlines() if 'panic' in line]
                srv.restart()
                c.reconnect().mount()
                raise AssertionError(f'barge died, exit {code}: {panic[-1:]}') from None


class MountAndExports(Case):
    def test_refused_starts(self):
        """MNT-03, MNT-09, ACC-01, ACC-08: a bad argument or table ends the process and nothing listens."""
        rest = (4, 64, 90, 0, 0)  # WORKERS to BUFFERS
        with tempfile.TemporaryDirectory() as d:
            table = Path(d) / 'exports'
            table.write_text('share *(ro)\n')
            for why, args, env in (('port 65536', (65536,), {}), ('port x', ('x',), {}),
                                   ('missing exports file', (0,), {'BARGE_EXPORTS': d + '/missing'}),
                                   ('relative export path', (0,), {'BARGE_EXPORTS': str(table)}),
                                   ('squash 501', (0, '.', *rest, '501'), {}), ('squash a:b', (0, '.', *rest, 'a:b'), {}),
                                   ('clients 127.0.0.1/24', (0, '.', *rest, 0, 1, 1, '127.0.0.1/24'), {})):
                with self.subTest(why), started(*args, **{'BARGE_EXPORTS': '0'} | env) as p:
                    self.assertNotIn(p.code, (None, 0), p.said[-300:])

    @needs_vm
    def test_defaults(self):
        """MNT-03, MNT-09: no arguments, a port alone, and which table BARGE_EXPORTS and /etc/barge.exports choose."""
        def look(port):
            with Client(port) as c:
                c.mount()
                return ({e.name for e in c.readdir(c.root)}, c.getattr(c.root, 'lease_time')['lease_time'],
                        c.at(c.root, CREATE('new')).status)
        for args, port, other in ((), 20490, 20591), ((20591,), 20591, 20490):
            with self.subTest(args=args), started(*args, BARGE_EXPORTS='0') as p:
                self.assertIsNone(p.code, p.said)
                names, lease, status = look(port)
                self.assertLessEqual({'share', 'barge.key'}, names)
                self.assertEqual((lease, status), (90, Status.ROFS))
                with self.assertRaises(ConnectionRefusedError): Client(other)
        default, named = Path('/etc/barge.exports'), Path('/run/exports')
        named.write_text('/run *(ro)\n')
        self.addCleanup(default.unlink, missing_ok=True)
        for there in False, True:
            if there: default.write_text('/srv *(ro)\n')
            for value, want in ((None, 'srv' if there else 'share'), ('', 'srv' if there else 'share'), ('0', 'share'), (str(named), 'run')):
                with self.subTest(default=there, BARGE_EXPORTS=value), started(**{} if value is None else {'BARGE_EXPORTS': value}) as p:
                    self.assertIsNone(p.code, p.said)
                    self.assertIn(want, look(20490)[0])

    def test_versions(self):
        """MNT-05: one connection, refused program, versions and minors, then the served ones."""
        with Server() as srv:
            c = srv.client(mount=False)
            call = c.rpc(vers=3)  # accepted, null verifier, PROG_MISMATCH, 4 to 4
            self.assertEqual(struct.unpack('>8I', c.conn.wait(call.xid, 10)), (call.xid, 1, 0, 0, 0, 2, 4, 4))
            with self.assertRaisesRegex(RpcError, 'PROG_UNAVAIL'): c.result(c.rpc(prog=100005, vers=3))
            for minor in 0, 3:
                r = c.compound([PUTROOTFH()], minor=minor)
                self.assertEqual((r.status, list(r)), (Status.MINOR_VERS_MISMATCH, []), minor)
            for c.minor in 1, 2: c.mount(complete=False)

    def test_client_owners(self):
        """MNT-07"""
        with Server() as srv:
            ids = [srv.client(owner, mount=False).exchange_id().clientid for owner in (b'm' * 151, b'o' * 1024, b'o' * 1023 + b'p')]
            self.assertEqual(len(set(ids)), 3)
            long = srv.client(b'o' * 1025, mount=False)
            try: self.assertNotEqual(long.compound([RAW(Op.EXCHANGE_ID, enc('vnwww', bytes(8), long.owner, 0, 0, 0))]).status, 0)
            except RpcError as refused: self.assertIn('GARBAGE_ARGS', str(refused))

    def test_root_is_an_export(self):
        """MNT-12: the tree itself exported, and a directory in it."""
        with Server(dirs=['sub/in'], exports='{export} *(rw)\n{export}/sub *(ro)\n') as srv:
            (srv.export / 'file').touch()
            c = srv.client()
            sub = c.walk('sub')
            self.assertEqual({e.name for e in c.readdir(c.root)}, {'file', 'sub'})
            root, nested = (c.getattr(fh, 'fsid', 'fileid') for fh in (c.root, sub))
            self.assertEqual(root['fileid'], os.stat(srv.export).st_ino)
            self.assertEqual(len({(0, 0), root['fsid'][1:], nested['fsid'][1:], (0,)}), 4)
            c.at(c.root, CREATE('new')).ok()
            self.assertEqual(c.at(sub, CREATE('new')).status, Status.ROFS)
            self.assertEqual(c.at(sub, LOOKUPP(), GETFH()).ok().value, c.root)

    def test_pseudo_root(self):
        """MNT-13: the eight operations on / and on a directory that only joins exports, with exports closed to this host."""
        with Server(dirs=['top', 'closed', 'deep/in', 'join/a', 'join/b'], exports='{export}/top *(rw)\n{export}/closed 10.0.0.1(rw)\n'
                    '{export}/deep/in 10.0.0.1(rw)\n{export}/join/a *(rw)\n{export}/join/b *(ro)\n') as srv:
            c = srv.client()
            join = c.walk('join')
            for node, fh, names in ('/', c.root, ['join', 'top']), ('/join', join, ['a', 'b']):
                with self.subTest(node):
                    pages = [[e.name for e in p.entries] for p in c.pages(fh, maxcount=110)]
                    self.assertEqual({len(p) for p in pages}, {1})
                    self.assertEqual(sorted(sum(pages, [])), names)
                    self.assertEqual(c.getattr(fh, 'type', 'fsid')['type'], Ftype.DIR)
                    self.assertEqual(c.getattr(fh, 'fsid')['fsid'][1], 0)
                    self.assertEqual(c.at(fh, ACCESS()).ok().value.access, 3)  # READ and LOOKUP
                    self.assertEqual(c.at(fh, SECINFO_NO_NAME()).ok().value, [1])
                    for n in names:
                        self.assertEqual(c.at(fh, SECINFO(n)).ok().value, [1])
                        c.at(fh, LOOKUP(n)).ok()
                    for op in LOOKUP('absent'), SECINFO('absent'): self.assertEqual(c.at(fh, op).status, Status.NOENT)
            for n in 'closed', 'deep':
                self.assertEqual([c.at(c.root, op).status for op in (LOOKUP(n), SECINFO(n))], [Status.ACCESS] * 2, n)
            self.assertEqual(c.at(join, LOOKUPP(), GETFH()).ok().value, c.root)
            self.assertEqual(c.at(c.root, LOOKUPP()).status, Status.NOENT)

    def test_nested_rules(self):
        """MNT-14: a read-only export below a directory of a writable one, then closed to this host."""
        table = '{export}/Media 127.0.0.1(rw)\n{export}/Media/a/icloud 127.0.0.1(ro)\n'
        with Server(dirs=['Media/a/icloud/in'], exports=table) as srv:
            c = srv.client()
            a = c.walk('Media/a')
            icloud = c.walk('icloud', a)
            self.assertEqual(c.at(icloud, CREATE('new')).status, Status.ROFS)
            self.assertEqual(c.at(icloud, LOOKUPP(), GETFH()).ok().value, a)
            c.at(a, CREATE('new')).ok()
            srv.restart(exports=table.replace('icloud 127.0.0.1', 'icloud 10.0.0.1'))
            c.reconnect().mount()
            for ops in [PUTFH(a), LOOKUP('icloud')], [PUTFH(a), OPEN('icloud')], [PUTFH(a), SECINFO('icloud')], [PUTFH(icloud)]:
                self.assertEqual(c.call(ops).status, Status.ACCESS)
            c.at(a, CREATE('more')).ok()
            self.assertEqual({e.name for e in c.readdir(c.walk('Media'))}, {'a'})

    def test_nested_in_a_closed_export(self):
        """MNT-15: the inner export admits this host, the one around it does not."""
        with Server(dirs=['Media/icloud', 'Media/private'], exports='{export}/Media 10.0.0.1(rw)\n{export}/Media/icloud 127.0.0.1(rw)\n') as srv:
            c = srv.client()
            r = c.at(c.root, LOOKUP('Media'), LOOKUP('icloud'), CREATE('new'))
            self.assertEqual([e.name for e in c.readdir(c.root)], ['Media'])
            self.assertEqual(r.status, Status.OK, r)
            self.assertNotEqual(c.at(c.root, LOOKUP('Media'), LOOKUP('private')).status, Status.OK)
            self.assertEqual([e.name for e in c.readdir(c.walk('Media'))], ['icloud'])

    def test_pseudo_directories_on_the_way(self):
        """MNT-20: exports inside one another, some closed to this host: a closed one that leads to an open one shows only the way there."""
        dirs = ['a/b/c/d', 'a/b/private', 'a/plain']
        def table(**hosts): return ''.join(f'{{export}}/{p} {hosts[p[-1]]}(rw)\n' for p in ('a', 'a/b', 'a/b/c/d') if p[-1] in hosts)
        def names(c, path): return sorted(e.name for e in c.readdir(c.walk(path)))
        yes, no = '127.0.0.1', '10.0.0.1'
        with Server(dirs=dirs, exports=table(a=yes, b=no, d=yes)) as srv:
            c = srv.client()
            with self.subTest('closed between two open ones'):
                self.assertEqual([names(c, p) for p in ('', 'a', 'a/b', 'a/b/c')], [['a'], ['b', 'plain'], ['c'], ['d']])
                self.assertEqual([e.attrs['fsid'][1] for e in c.readdir(c.walk('a'), ('fsid', 'rdattr_error')) if e.name == 'b'], [0])
                self.assertEqual(c.at(c.walk('a/b'), LOOKUP('private')).status, Status.NOENT)
                self.assertEqual(c.at(c.walk('a/b'), CREATE('new')).status, Status.ROFS)
                up = [c.at(c.walk('a/b/c/d'), *[LOOKUPP()] * n, GETFH()).ok().value for n in (1, 2, 3, 4)]
                self.assertEqual(up, [c.walk(p) for p in ('a/b/c', 'a/b', 'a', '')])
        with Server(dirs=dirs, exports='{export} 10.0.0.1(rw)\n' + table(b=yes)) as srv, self.subTest('the root itself closed'):
            c = srv.client()
            self.assertEqual([names(c, p) for p in ('', 'a', 'a/b')], [['a'], ['b'], ['c', 'private']])
            self.assertEqual(c.at(c.walk('a/b'), LOOKUPP(), LOOKUPP(), GETFH()).ok().value, c.root)

    def test_filesystem_ids(self):
        """MNT-16: three exports of one filesystem, one inside another."""
        with Server(dirs=['a/in', 'a/sub', 'b'], exports='{export}/a *(rw)\n{export}/b *(rw)\n{export}/a/in *(rw)\n') as srv:
            c = srv.client()
            def ids(): return {p: c.getattr(c.walk(p), 'fsid')['fsid'] for p in ('', 'a', 'b', 'a/in', 'a/sub')}
            first = ids()
            self.assertEqual((len(set(first.values())), first['']), (4, (first[''][0], 0)))
            self.assertEqual(first['a/sub'], first['a'])
            srv.restart()
            c.reconnect().mount()
            self.assertEqual(ids(), first)
            entries = {e.name: e.attrs for e in c.readdir(c.walk('a'), ('fsid', 'fileid', 'mounted_on_fileid'))}
            self.assertEqual((entries['in']['fsid'], entries['sub']['fsid']), (first['a/in'], first['a']))
            self.assertEqual(entries['sub']['mounted_on_fileid'], entries['sub']['fileid'])
            self.assertNotEqual(entries['in']['mounted_on_fileid'], entries['in']['fileid'])


class DirectoryListing(Case):
    @needs_vm
    def test_cookies(self):
        """DIR-01: entries listed so far are removed, or new ones made, before each resume; barge restarts once on the way."""
        for fs, maxcount, removing in itertools.product(('/ext4', '/btrfs'), (110, 4096), (True, False)):
            with self.subTest(fs=fs, maxcount=maxcount, removing=removing), scratch(fs), Server(dirs=['d'], verbose=0) as srv:
                names = {f'{i:04}' for i in range(1000 if maxcount == 110 else 3000)}
                for n in names: (srv.export / 'd' / n).touch()
                c = srv.client()
                fh, seen, cookie, eof, restarted = c.walk('d'), [], 0, False, False
                while not eof:
                    page = c.at(fh, READDIR(cookie, maxcount=maxcount)).ok().value
                    if maxcount == 110: self.assertEqual(len(page.entries), 1)
                    seen, cookie, eof = seen + [e.name for e in page.entries], page.entries[-1].cookie, page.eof
                    for e in page.entries:
                        if removing: (srv.export / 'd' / e.name).unlink()
                        elif len(seen) % 10 == 0: (srv.export / 'd' / f'new-{e.name}').touch(exist_ok=True)
                    if len(seen) > 500 and not restarted:
                        srv.restart()
                        c.reconnect().mount()
                        restarted = True
                self.assertEqual(sorted(n for n in seen if n in names), sorted(names))
    test_cookies.first = True  # two minutes of an emulated Python

    def test_unreadable_entries(self):
        """DIR-04: a nested export closed to this host and, in the guest, a mounted proc, which has no file handles."""
        with Server(dirs=['d/closed', 'd/dir', 'd/proc'], exports='{export}/d *(ro)\n{export}/d/closed 10.0.0.1(ro)\n') as srv:
            (srv.export / 'd/file').touch()
            bad = {'closed'}
            if vm:
                subprocess.run(['mount', '-t', 'proc', 'proc', srv.export / 'd/proc'], check=True)
                self.addCleanup(subprocess.run, ['umount', srv.export / 'd/proc'], stderr=subprocess.DEVNULL)
                bad.add('proc')
            c = srv.client()
            fh = c.walk('d')
            listed = {e.name: e.attrs for e in c.readdir(fh, ('type', 'fileid', 'rdattr_error', 'filehandle'))}
            without = c.at(fh, READDIR())
            if vm: subprocess.run(['umount', srv.export / 'd/proc'], check=True)
            self.assertEqual({n for n, a in listed.items() if a['rdattr_error']}, bad)
            self.assertEqual({n: set(a) for n, a in listed.items()}, {n: {'rdattr_error'} if n in bad else
                             {'type', 'fileid', 'rdattr_error', 'filehandle'} for n in ('closed', 'dir', 'file', 'proc')})
            self.assertEqual((without.status in (0, Status.NOENT), without.value), (False, None))
            if vm:  # without the closed export, proc's own error is the answer
                self.assertEqual(listed['closed']['rdattr_error'], Status.ACCESS)

    def test_vanishing_entries(self):
        """DIR-06"""
        with Server(verbose=0) as srv:
            kept, stop = {f'kept-{i}' for i in range(40)}, threading.Event()
            for n in kept: (srv.export / n).touch()
            def churn():
                for i in itertools.count():
                    if stop.is_set(): return
                    path = srv.export / f'brief-{i % 50}'
                    path.touch()
                    path.unlink()
            churner = threading.Thread(target=churn)
            churner.start()
            try:
                c, pages = srv.client(), 0
                while pages < (1000 if linux else 100):
                    # a Mac counts cookies itself (a listed limit), so its listing is one page
                    attrs = ('type', 'fileid', 'filehandle', *(('rdattr_error',) if pages % 2 else ()))
                    listing = list(c.pages(c.root, attrs, 2048 if linux else 65536))
                    pages += len(listing)
                    entries = [e for p in listing for e in p.entries]
                    self.assertEqual({e.attrs.get('rdattr_error', 0) for e in entries}, {0})
                    self.assertEqual(sorted(e.name for e in entries if e.name in kept), sorted(kept))
            finally:
                stop.set()
                churner.join()

    @needs_linux
    def test_deep_paths(self):
        """DIR-07: paths past 1,024 and 4,096 bytes, made and used through handles."""
        name, want = 'd' * 200, dict.fromkeys(('OPEN', 'WRITE', 'READDIR', 'LOOKUP', 'SETATTR', 'RENAME', 'REMOVE', 'LOOKUPP'), 'OK')
        with Server(delegations=0) as srv:
            c = srv.client()
            fh = c.root
            for depth in range(1, 25):
                above, fh = fh, c.at(fh, CREATE(name), GETFH()).ok().value
                if depth not in (1, 6, 24): continue
                with self.subTest(path_bytes=len(str(srv.export)) + 201 * depth):
                    self.assertEqual(len(fh), len(c.walk(name)))
                    r = c.at(fh, OPEN('f', SHARE_BOTH, create=UNCHECKED), GETFH()).ok()
                    f, sid = r.value, r.get(Op.OPEN).stateid
                    listing = c.at(fh, READDIR(attrs=['filehandle', 'rdattr_error']))
                    got = dict(OPEN=r, WRITE=c.at(f, WRITE(b'x', sid), CLOSE(sid)), READDIR=listing, LOOKUP=c.at(fh, LOOKUP('f'), GETFH()),
                               SETATTR=c.at(f, SETATTR({'mode': 0o600, 'size': 0, 'time_modify_set': (7, 0)})), LOOKUPP=c.at(fh, LOOKUPP(), GETFH()),
                               RENAME=c.call([PUTFH(fh), SAVEFH(), RENAME('f', 'g')]), REMOVE=c.at(fh, REMOVE('g')))
                    self.assertEqual({k: Status(v.status).name for k, v in got.items()}, want)
                    self.assertEqual([(e.name, e.attrs['filehandle']) for e in listing.value.entries if e.name == 'f'], [('f', f)])
                    self.assertEqual((got['LOOKUP'].value, got['LOOKUPP'].value), (f, above))

    def test_name_not_utf8(self):
        """OPS-90: a name the filesystem refuses as not UTF-8 is INVAL (RFC 8881 14.4), as on macOS; ext4 takes any bytes."""
        with Server() as srv:
            c = srv.client()
            self.assertEqual(c.at(c.root, CREATE(b'\xff\xfe')).status, Status.INVAL if sys.platform == 'darwin' else Status.OK)

    def test_name_length(self):
        """DIR-08"""
        with Server(dirs=['x'], exports='{export}/x *(rw)\n') as srv:
            c = srv.client()
            x = c.walk('x')
            f = c.open('f', start=x, create=UNCHECKED)
            for n in 'b' * 255, 'b' * 256:
                got = {k: c.call(ops).status for k, ops in {
                    'LOOKUP': [PUTFH(x), LOOKUP(n)], 'OPEN': [PUTFH(x), OPEN(n)], 'REMOVE': [PUTFH(x), REMOVE(n)],
                    'RENAME from': [PUTFH(x), SAVEFH(), RENAME(n, 'g')], 'LOOKUP in /': [PUTROOTFH(), LOOKUP(n)],
                    'OPEN in /': [PUTROOTFH(), OPEN(n)], 'CREATE': [PUTFH(x), CREATE('1' + n[1:])],
                    'OPEN create': [PUTFH(x), OPEN('2' + n[1:], create=GUARDED)], 'LINK': [PUTFH(f.fh), SAVEFH(), PUTFH(x), LINK('3' + n[1:])],
                    'RENAME to': [PUTFH(x), SAVEFH(), RENAME('f', '4' + n[1:])]}.items()}
                with self.subTest(length=len(n)):
                    self.assertEqual(got, dict.fromkeys(got, Status.NAMETOOLONG) if len(n) == 256 else {k: Status.NOENT if i < 6 else Status.OK
                                                                                                        for i, k in enumerate(got)})
                if len(n) == 255: c.at(x, SAVEFH(), RENAME('4' + n[1:], 'f'))
            self.assertEqual(sorted(os.listdir(srv.export / 'x')), ['1' + 'b' * 254, '2' + 'b' * 254, '3' + 'b' * 254, 'f'])


class FileAttributes(Case):
    def test_getattr_bitmap(self):
        """ATT-01: every attribute at once and each alone, a bitmap of four words, on every kind of object."""
        asked = [*range(96), 100, 127]
        with Server(dirs=['x/dir'], exports='{export}/x *(rw)\n') as srv:
            (srv.export / 'x/file').write_bytes(b'data')
            (srv.export / 'x/link').symlink_to('file')
            c = srv.client()
            file = c.walk('x/file')
            for kind, fh in {'file': file, 'directory': c.walk('x/dir'), 'symlink': c.walk('x/link'), 'pseudo-root': c.root,
                             'named attribute': attr(c, file, 'a', b'v'), 'attribute directory': c.at(file, OPENATTR(), GETFH()).ok().value}.items():
                supported = c.getattr(fh, 'supported_attrs')['supported_attrs']
                self.assertLessEqual({'time_access_set', 'time_modify_set', 'mode', 'size'}, supported)
                want = supported - {'time_access_set', 'time_modify_set'}
                def answer(numbers): return {ATTRS[n] for n in numbers if n < len(ATTRS)} & want
                for part in asked, asked[:48], asked[48:]:
                    with self.case(srv, c, on=kind, asked=f'{len(part)} attributes'): self.assertEqual(set(c.getattr(fh, *part)), answer(part))
                with self.case(srv, c, on=kind, asked='each alone'):
                    self.assertEqual([set(r.value) for r in c.at(fh, *map(GETATTR, asked)).ok()[1:]], [answer([n]) for n in asked])

    @needs_vm
    def test_space(self):
        """ATT-02"""
        for fs in '/ext4', '/btrfs':
            with self.subTest(fs), scratch(fs), Server(dirs=['dir'], verbose=0) as srv:
                (srv.export / 'empty').touch()
                (srv.export / 'one').write_bytes(b'1')
                with open(srv.export / 'sparse', 'wb') as f: f.truncate(1 << 30); f.write(b'x' * 8192)
                c = srv.client()
                def space():
                    v = os.statvfs(srv.export)
                    return dict(files_avail=v.f_ffree, files_free=v.f_ffree, files_total=v.f_files, space_avail=v.f_bavail * v.f_frsize,
                                space_free=v.f_bfree * v.f_frsize, space_total=v.f_blocks * v.f_frsize)
                for _ in range(20):  # the other tests write to this filesystem too: barge's answer lies between the numbers before and after it
                    os.sync()
                    before, got, after = space(), c.getattr(c.root, *space()), space()
                    if all(min(before[k], after[k]) <= got[k] <= max(before[k], after[k]) for k in before): break
                else: self.fail(f'{got} is not between {before} and {after}')
                if fs == '/ext4': self.assertLess(got['space_avail'], got['space_free'])
                used = {p.name: p.stat().st_blocks * 512 for p in srv.export.iterdir()}
                self.assertEqual({n: c.getattr(c.walk(n), 'space_used')['space_used'] for n in used}, used)
                self.assertEqual({e.name: e.attrs['space_used'] for e in c.readdir(c.root, ['space_used'])}, used)

    def test_change(self):
        """ATT-04: a change on the server's side, a tick after the last, always moves the change attribute; a read never does."""
        with Server() as srv:
            f, tick = srv.export / 'f', srv.state / 'tick'
            f.write_bytes(b'data')
            tick.touch()
            c = srv.client()
            fh = c.walk('f')
            steps = dict(chmod=lambda: f.chmod(0o600), link=lambda: os.link(f, srv.export / 'g'), unlink=lambda: (srv.export / 'g').unlink(),
                         rename=lambda: f.rename(srv.export / 'h') and f.with_name('h').rename(f), utimes=lambda: os.utime(f, (1, 1)),
                         write=lambda: f.write_bytes(b'DATA'))
            if vm: steps |= dict(chown=lambda: os.chown(f, 501, 20), setxattr=lambda: os.setxattr(f, 'user.a', b'v'))
            for what, step in steps.items():
                before = c.getattr(fh, 'change')
                while tick.stat().st_ctime_ns <= f.stat().st_ctime_ns: os.utime(tick)
                step()
                with self.subTest(what): self.assertNotEqual(c.getattr(fh, 'change'), before)
            before = c.getattr(fh, 'change')
            while tick.stat().st_ctime_ns <= f.stat().st_ctime_ns: os.utime(tick)
            f.read_bytes()
            c.at(fh, READ()).ok()
            self.assertEqual(c.getattr(fh, 'change'), before)

    @needs_vm
    def test_setattr_each(self):
        """ATT-06: as root without squash, each attribute alone and then all of them."""
        fields = dict(size='st_size', mode='st_mode', owner='st_uid', owner_group='st_gid', time_access_set='st_atime_ns', time_modify_set='st_mtime_ns')
        given = dict(size=2**32 + 1, mode=0o4751, owner='501', owner_group='20', time_access_set=10**18 + 1, time_modify_set=10**18 + 2)
        cases = [{'size': 0}, {'size': 40}, {'size': 5000}, *({k: v} for k, v in given.items()), {'time_access_set': None}, {'time_modify_set': None}, given]
        with Server() as srv:
            c = srv.client()
            f = srv.export / 'f'
            for asked in cases:
                with self.subTest(asked=asked):
                    f.unlink(missing_ok=True)
                    put(f, 1002, 1002, 0o644, b'x' * 100)
                    os.utime(f, (100, 200))
                    old, start = os.stat(f), time.time_ns() - 10**8
                    self.assertEqual(c.at(c.walk('f'), SETATTR(asked)).ok().value, set(asked))
                    new = os.stat(f)
                    for k, field in fields.items():
                        value = getattr(new, field) & (0o7777 if k == 'mode' else -1)
                        if k in asked and asked[k] is not None: self.assertEqual(value, int(asked[k]), k)
                        elif k in asked or k == 'time_modify_set' and 'size' in asked: self.assertTrue(start < value < time.time_ns(), k)
                        else: self.assertEqual(getattr(new, field), getattr(old, field), k)
                    with open(f, 'rb') as disk: self.assertEqual(disk.read(6000), (b'x' * min(new.st_size, 100)).ljust(min(new.st_size, 6000), b'\0'))

    def test_time_range(self):
        """ATT-08: what the filesystem keeps of a time when a local process sets it decides what a SETATTR may answer."""
        with Server() as srv:
            c = srv.client()
            f, twin = srv.export / 'f', srv.export / 'twin'
            for p in f, twin: p.touch()
            fh = c.walk('f')
            for sec, nsec in (-1, 0), (0, 0), (2**31 - 1, 0), (2**31, 0), (2**32, 0), (2**62, 0), (5, 999999999), (5, 10**9), (5, 0x3ffffffe), (5, 2**31):
                with self.case(srv, c, sec=sec, nsec=nsec):
                    os.utime(f, (77, 77))
                    r = c.at(fh, SETATTR({'time_access_set': (sec, nsec), 'time_modify_set': (sec, nsec)}))
                    got = c.getattr(fh, 'time_access', 'time_modify')
                    if r.status == Status.OK:
                        os.utime(twin, ns=(sec * 10**9 + nsec,) * 2)
                        self.assertLess(nsec, 10**9)
                        kept = os.stat(twin).st_mtime_ns
                        self.assertEqual((got['time_access'].ns, got['time_modify'].ns, os.stat(f).st_mtime_ns), (kept,) * 3)
                    else:
                        self.assertEqual((r.value, got), (set(), {'time_access': (77, 0), 'time_modify': (77, 0)}))
                    if nsec >= 10**9: self.assertEqual(r.status, Status.INVAL)

    def test_hidden(self):
        """ATT-12"""
        with Server() as srv:
            c = srv.client()
            makers = dict(UNCHECKED=UNCHECKED, GUARDED=GUARDED, EXCLUSIVE4_1=EXCLUSIVE4_1, CREATE=None)
            for hidden, status in (False, Status.OK), (True, Status.ATTRNOTSUPP):
                for more in {}, {'mode': 0o600}:
                    (srv.export / 'f').write_bytes(b'data')
                    os.chmod(srv.export / 'f', 0o644)
                    attrs = {'hidden': hidden, **more}
                    with self.subTest(op='SETATTR', attrs=attrs):
                        self.assertEqual(c.at(c.walk('f'), SETATTR(attrs)).status, status)
                        self.assertEqual(os.stat(srv.export / 'f').st_mode & 0o777, 0o600 if more and not hidden else 0o644)
                    for how, mode in makers.items():
                        new = f'{how}-{hidden}-{len(more)}'
                        with self.subTest(op=how, attrs=attrs):
                            op = CREATE(new, attrs=attrs) if mode is None else OPEN(new, SHARE_BOTH, create=mode, attrs=attrs)
                            self.assertEqual(c.at(c.root, op).status, status)
                            self.assertEqual((srv.export / new).exists(), not hidden)

    def test_owner_strings(self):
        """ATT-13: only a plain decimal number names an owner or a group without squash."""
        for table in None, '{export}/x *(rw,no_all_squash)\n':
            with Server(dirs=['x'], exports=table) as srv:
                c, f = srv.client(), srv.export / 'x/f'
                f.touch()
                x, fh, old = c.walk('x'), c.walk('x/f'), os.stat(f)
                for who, own in ('owner', old.st_uid), ('owner_group', old.st_gid):
                    c.at(fh, SETATTR({who: str(own)})).ok()
                    digits = str(own)
                    for bad in '', 'art@local', f'+{own}', f'{digits[0]}_{digits[1:] or 0}', '-1', f'{own} ', '4294967296':
                        with self.subTest(table=table, who=who, value=bad):
                            got = [c.at(fh, SETATTR({who: bad})).status, c.at(x, OPEN('new', SHARE_BOTH, create=UNCHECKED, attrs={who: bad})).status,
                                   c.at(x, CREATE('dir', attrs={who: bad})).status]
                            left = sorted(os.listdir(srv.export / 'x'))
                            for p in 'new', 'dir': shutil.rmtree(f.with_name(p)) if p == 'dir' and p in left else f.with_name(p).unlink(missing_ok=True)
                            self.assertEqual((got, left), ([Status.BADOWNER] * 3, ['f']))
                            self.assertEqual((os.stat(f).st_uid, os.stat(f).st_gid), (old.st_uid, old.st_gid))


def siphash(key, data):
    """SipHash-2-4, written from its paper."""
    mask = 2**64 - 1
    k0, k1 = struct.unpack('<QQ', key)
    v = [k0 ^ 0x736f6d6570736575, k1 ^ 0x646f72616e646f6d, k0 ^ 0x6c7967656e657261, k1 ^ 0x7465646279746573]
    def rotate(x, n): return (x << n | x >> 64 - n) & mask
    def rounds(n):
        for _ in range(n):
            for a, b, c, d, r, s in (0, 1, 2, 3, 13, 16), (2, 1, 0, 3, 17, 21):
                if a == 0:
                    v[0] = v[0] + v[1] & mask; v[1] = rotate(v[1], 13) ^ v[0]; v[0] = rotate(v[0], 32)
                    v[2] = v[2] + v[3] & mask; v[3] = rotate(v[3], 16) ^ v[2]
                else:
                    v[0] = v[0] + v[3] & mask; v[3] = rotate(v[3], 21) ^ v[0]
                    v[2] = v[2] + v[1] & mask; v[1] = rotate(v[1], 17) ^ v[2]; v[2] = rotate(v[2], 32)
    padded = data + bytes(7 - len(data) % 8) + bytes([len(data) & 0xff])
    for (m,) in struct.iter_unpack('<Q', padded):
        v[3] ^= m
        rounds(2)
        v[0] ^= m
    v[2] ^= 0xff
    rounds(4)
    return struct.pack('<Q', v[0] ^ v[1] ^ v[2] ^ v[3])

def kernel_handle(path):
    """name_to_handle_at's type and bytes; on a Mac, where there is none, type 0 and the inode number."""
    if not linux: return 0, struct.pack('<Q', os.lstat(path).st_ino)
    buf, mount = ctypes.create_string_buffer(struct.pack('Ii', 128, 0), 136), ctypes.c_int()
    number = {'x86_64': 303, 'aarch64': 264}[os.uname().machine]
    if ctypes.CDLL(None, use_errno=True).syscall(number, -100, os.fsencode(path), buf, ctypes.byref(mount), 0): raise OSError(ctypes.get_errno())
    size, kind = struct.unpack_from('Ii', buf.raw)
    return kind, buf.raw[8:8 + size]


class FileHandles(Case):
    def test_layout(self):
        """FH-01: type, export index, the kernel's handle, and a tag this test computes itself from barge.key."""
        self.assertEqual(siphash(bytes(range(16)), bytes(range(15))).hex(), 'e545be4961ca29a1')  # the paper's example
        with Server(dirs=['a', 'b/c'], exports='{export}/a *(rw)\n{export}/b/c *(rw)\n') as srv:
            (srv.export / 'b/c/f').touch()
            c, key = srv.client(), (srv.state / 'barge.key').read_bytes()
            for path, index in ('', None), ('b', None), ('a', 0), ('b/c', 1), ('b/c/f', 1):
                with self.subTest(path or '/'):
                    fh = c.walk(path)
                    self.assertEqual(fh[-8:], siphash(key, fh[:-8]))
                    if index is None: self.assertEqual(fh[1], 0xff)
                    else: self.assertEqual((fh[0], fh[1], fh[2:-8]), (kernel_handle(srv.export / path)[0], index, kernel_handle(srv.export / path)[1]))
            self.assertEqual(len({c.walk(p) for p in ('', 'b')}), 2)

    def test_replaced_handle_is_stale(self):
        with Server() as srv:
            c = srv.client()
            path = srv.export / 'f'
            path.write_bytes(b'old')
            for i in range(16):
                old = c.walk('f')
                replacement = srv.export / 'replacement'
                replacement.write_bytes(bytes(i + 1))
                with path.open('rb'):  # a local fd is not an NFS open
                    replacement.replace(path)
                    self.assertEqual(c.at(old, GETATTR('size')).status, Status.STALE)

    def test_follows_the_inode(self):
        """FH-02: an open file through renames above it, of a directory, and of another file over its name."""
        with Server(dirs=['a/b', 'c']) as srv:
            (srv.export / 'a/b/f').write_bytes(b'old')
            (srv.export / 'new').write_bytes(b'new')
            c = srv.client()
            f, b = c.open('a/b/f'), c.walk('a/b')
            os.rename(srv.export / 'a', srv.export / 'z')
            self.assertEqual((c.read(f), c.at(b, LOOKUPP(), GETFH()).ok().value), (b'old', c.walk('z')))
            os.rename(srv.export / 'z/b', srv.export / 'c/b')
            self.assertEqual((c.read(f), c.at(b, LOOKUPP(), GETFH()).ok().value), (b'old', c.walk('c')))
            os.rename(srv.export / 'new', srv.export / 'c/b/f')
            self.assertEqual(c.read(c.walk('c/b/f')), b'new')
            if linux: self.assertEqual(c.read(f), b'old')  # a Mac cannot reach an inode with no name

    @needs_vm
    def test_reused_inode(self):
        """FH-03"""
        with scratch('/ext4'), Server() as srv:
            c, f = srv.client(), srv.export / 'f'
            f.write_bytes(b'old')
            ino, fh = os.stat(f).st_ino, c.walk('f')
            f.unlink()
            for i in range(20000):
                f = srv.export / f'n{i}'
                f.write_bytes(b'secret')
                if os.stat(f).st_ino == ino: break
            else: self.skipTest('ext4 did not use the inode number again')
            self.assertEqual(c.at(fh, READ()).status, Status.STALE)
            self.assertNotEqual(c.walk(f.name), fh)

    @needs_vm
    def test_mounted_below(self):
        """FH-04: another ext4 mounted inside the export; its root has the same inode number and generation as /ext4's."""
        with scratch('/ext4'), Server(dirs=['x/usb'], exports='{export}/x *(rw)\n') as srv:
            image, usb = srv.dir / 'image', srv.export / 'x/usb'
            with open(image, 'wb') as f: f.truncate(16 << 20)
            subprocess.run(['mkfs.ext4', '-qF', image], check=True)
            subprocess.run(['sh', '-c', 'modprobe loop; mount -o loop "$0" "$1"', image, usb], check=True)
            try:
                (usb / 'on-usb').write_bytes(b'usb')
                c = srv.client()
                x = c.walk('x')
                for op in LOOKUP('usb'), OPEN('usb'), REMOVE('usb'), RENAME('usb', 'moved'):
                    self.assertEqual(c.call([PUTFH(x), SAVEFH(), op]).status, Status.ACCESS, op)
                self.assertEqual({e.name: e.attrs['rdattr_error'] for e in c.readdir(x, ('fileid', 'rdattr_error'))}, {'usb': Status.ACCESS})
                with self.subTest('the handle an older barge gave out'):
                    kind, body = kernel_handle(usb)
                    fh = bytes([kind, x[1]]) + body
                    self.assertEqual(c.at(fh + siphash((srv.state / 'barge.key').read_bytes(), fh), READDIR()).status, Status.STALE)
                with self.subTest('exported as well'):
                    srv.restart(exports='{export}/x *(rw)\n{export}/x/usb *(rw)\n')
                    c.reconnect().mount()
                    self.assertEqual({e.name for e in c.readdir(c.walk('x/usb'))}, {'on-usb', 'lost+found'})
                    self.assertEqual(c.at(c.walk('x/usb/on-usb'), READ()).ok().value.data, b'usb')
            finally:
                srv.kill()  # it holds the root of an export open
                subprocess.run(['umount', usb], check=True)

    @needs_vm
    def test_file_mounted_below(self):
        """FH-10: a file bind-mounted over one in the export: refused, and an OPEN that truncates does not empty it."""
        with Server(delegations=0) as srv:
            (srv.export / 'f').touch()
            (outside := srv.dir / 'outside').write_bytes(b'data')
            subprocess.run(['mount', '--bind', outside, srv.export / 'f'], check=True)
            try:
                c = srv.client()
                for op in LOOKUP('f'), OPEN('f'), OPEN('f', SHARE_BOTH, create=UNCHECKED, attrs={'size': 0}):
                    self.assertEqual(c.at(c.root, op).status, Status.ACCESS)
                self.assertEqual(outside.read_bytes(), b'data')
            finally: subprocess.run(['umount', srv.export / 'f'], check=True)

    def test_moved_out(self):
        """FH-11: a directory moved out of the export is STALE; one in an export that is itself renamed is not (Linux)."""
        with Server(dirs=['x/d', 'x/e'], exports='{export}/x *(rw)\n') as srv:
            c = srv.client()
            d, e = c.walk('x/d'), c.walk('x/e')
            os.rename(srv.export / 'x/d', srv.export / 'd')
            self.assertEqual((c.at(d, READDIR()).status, c.at(e, READDIR()).status), (Status.STALE, Status.OK))
            if linux:
                os.rename(srv.export / 'x', srv.export / 'y')
                self.assertEqual(c.at(e, LOOKUPP(), GETFH()).ok().value, c.at(c.root, LOOKUP('x'), GETFH()).ok().value)

    def test_hard_links(self):
        """FH-05"""
        with Server(dirs=['d']) as srv:
            (srv.export / 'f').write_bytes(b'data')
            os.link(srv.export / 'f', srv.export / 'd/g')
            a, b = srv.client('a'), srv.client('b')
            seen = [(a.walk(p), a.getattr(a.walk(p), 'fileid')['fileid']) for p in ('f', 'd/g')]
            seen += [(e.attrs['filehandle'], e.attrs['fileid']) for d in ('', 'd') for e in a.readdir(a.walk(d), ('filehandle', 'fileid')) if e.name in 'fg']
            self.assertEqual(seen, [(seen[0][0], os.stat(srv.export / 'f').st_ino)] * 4)
            a.open('f', SHARE_READ, DENY_WRITE)
            self.assertEqual(b.at(b.walk('d'), OPEN('g', SHARE_WRITE)).status, Status.SHARE_DENIED)

    def test_unverifiable(self):
        """FH-07"""
        table = '{export}/x *(rw)\n{export}/y *(rw)\n'
        with Server(dirs=['x', 'y'], exports=table, verbose=0) as srv:
            for n in 'x/f', 'x/g', 'y/f': (srv.export / n).touch()
            c = srv.client()
            f, g, gone = c.walk('x/f'), c.walk('x/g'), c.walk('y/f')
            handles = {'plain': f, 'named attribute': attr(c, f, 'attr', b'v'), 'pseudo': c.root}
            for kind, fh in handles.items():
                got = {i: c.at(fh[:i] + bytes([fh[i] ^ bit]) + fh[i + 1:]).status for i in range(len(fh)) for bit in (1, 0x80)}
                self.assertEqual(got, dict.fromkeys(range(len(fh)), Status.STALE), kind)
                self.assertEqual({c.at(bad).status for bad in (b'', fh[:13], fh.ljust(129, b'x'))}, {Status.BADHANDLE}, kind)
            self.assertEqual(c.at(f[:-8] + g[-8:]).status, Status.STALE)
            srv.restart(exports=table.splitlines()[0])
            c.reconnect().mount()
            c.at(f).ok()
            self.assertEqual(c.at(gone).status, Status.STALE)

    def test_restarts(self):
        """FH-08"""
        table = '{export}/x *(rw)\n{export}/deep/y *(rw)\n'
        with Server(dirs=['x/d', 'deep/y', 'new'], exports=table) as srv:
            (srv.export / 'x/f').touch()
            c = srv.client()
            handles = [c.walk(p) for p in ('x/f', 'x/d', 'x', 'deep', '')]
            handles.append(attr(c, handles[0], 'a', b'v'))
            for change, want in (lambda: srv.restart(), Status.OK), (lambda: srv.restart(exports=table + '{export}/new *(ro)\n'), Status.OK):
                change()
                c.reconnect().mount()
                self.assertEqual([c.at(fh, GETATTR('type')).status for fh in handles], [want] * 6)
            srv.kill()
            (srv.state / 'barge.key').unlink()
            srv.start()
            c.reconnect().mount()
            self.assertEqual([c.at(fh).status for fh in handles], [Status.STALE] * 6)

    def test_reordered_exports(self):
        """FH-09: a read-only export's handle never comes under another export's rules."""
        with Server(dirs=['a', 'b'], exports='{export}/a *(ro)\n{export}/b *(rw)\n') as srv:
            c = srv.client()
            a = c.walk('a')
            srv.restart(exports='{export}/b *(rw)\n{export}/a *(ro)\n')
            c.reconnect().mount()
            self.assertEqual(c.at(a, CREATE('new')).status, Status.ROFS)
            self.assertEqual(os.listdir(srv.export / 'a'), [])

    @unittest.skipUnless(sys.platform == 'darwin' and os.geteuid() != 0, 'macOS permission check')
    def test_unreadable_directory(self):
        with Server(dirs=['closed']) as srv:
            c = srv.client()
            fh = c.walk('closed')
            path = srv.export / 'closed'
            path.chmod(0)
            try:
                self.assertEqual(c.at(fh, READDIR()).status, Status.ACCESS)
            finally:
                path.chmod(0o700)

    def test_export_mode_switch(self):
        with Server(dirs=['sub']) as srv:
            c = srv.client()
            root = c.walk('')
            srv.restart(exports='{export}/sub *(rw)\n')
            c.reconnect().mount()
            sub = c.walk('sub')
            self.assertNotEqual(root[1], sub[1])
            self.assertEqual(c.at(root).status, Status.STALE)
            srv.restart(exports=None)
            c.reconnect().mount()
            self.assertEqual(c.walk(''), root)
            self.assertEqual(c.at(sub).status, Status.STALE)

    def test_export_numbers(self):
        """FH-12: a path keeps its number, in handles and fsid, whatever the table's order; a line that goes takes its handles with it."""
        def row(*names): return ''.join(f'{{export}}/{n} *(rw)\n' for n in names)
        with Server(dirs=['a', 'b', 'c/d', 'c/e', 'f/g'], exports=row('a', 'b', 'c/d', 'f/g')) as srv:
            c = srv.client()
            def seen(*paths): return {p: (c.walk(p), c.getattr(c.walk(p), 'fsid')['fsid']) for p in paths}
            def again(*names):
                srv.restart(exports=row(*names))
                c.reconnect().mount()
            first = seen('a', 'b', 'c/d', 'c', 'f', 'f/g')
            numbers = srv.state / 'barge.numbers'
            kept = numbers.read_bytes()
            again('f/g', 'c/d', 'b', 'a')
            self.assertEqual((seen(*first), numbers.read_bytes()), (first, kept))
            again('c/e', 'b')  # a's place in the table goes to a new path
            self.assertEqual([c.at(first[p][0]).status for p in ('a', 'b', 'c/d')], [Status.STALE, Status.OK, Status.STALE])
            self.assertNotIn(c.walk('c/e')[1], {fh[1] for fh, _ in first.values()})
            again('a', 'b', 'c/d', 'f/g')
            self.assertEqual(seen(*first), first)
            numbers.write_bytes(b'["' + bytes(srv.export) + b'/a')
            with self.assertRaisesRegex(RuntimeError, 'barge.numbers'): srv.restart()
            srv.kill()
            numbers.write_bytes(kept)
            srv.start()

    def test_first_numbers(self):
        """FH-13: a state directory from before barge.numbers: the table's order numbers its exports, as their handles do already."""
        with Server(dirs=['a', 'b'], exports='{export}/a *(rw)\n{export}/b *(rw)\n') as srv:
            c = srv.client()
            first = c.walk('a'), c.walk('b')
            self.assertEqual([fh[1] for fh in first], [0, 1])
            srv.kill()
            (srv.state / 'barge.numbers').unlink()
            srv.start()
            c.reconnect().mount()
            self.assertEqual([c.at(fh, GETATTR('type')).status for fh in first], [Status.OK] * 2)


@needs_vm
class AccessControl(Case):
    """Squash is 501:1000 unless a test says otherwise; 1002 is another user, in group 1000 or in 1002."""
    def test_unsquashed_root_without_search_bits(self):
        with Server(dirs=['closed']) as srv:
            c = srv.client()
            d = srv.export / 'closed'
            (d / 'f').touch()
            fh = c.walk('closed')
            d.chmod(0)
            c.at(fh, REMOVE('f')).ok()
            self.assertFalse((d / 'f').exists())

    def test_squash_ids(self):
        """ACC-01"""
        def make(c, path):
            fh = c.walk(path)
            c.at(fh, CREATE('d')).ok()
            c.at(fh, CREATE('l', Ftype.LNK, target='x')).ok()
            c.close(c.open('f', SHARE_BOTH, start=fh, create=UNCHECKED))
        def owners(path): return {(p.lstat().st_uid, p.lstat().st_gid) for p in path.iterdir()}
        with Server(dirs=['ids', 'all', 'none'], exports='{export}/ids *(rw,all_squash,anonuid=501,anongid=20)\n{export}/all *(rw,all_squash)\n'
                    '{export}/none *(rw)\n') as srv:
            c = srv.client(cred=Cred(1234, 1234))
            for path, ids in ('ids', (501, 20)), ('all', (65534, 65534)), ('none', (0, 0)):
                os.chmod(srv.export / path, 0o777)
                make(c, path)
                self.assertEqual(owners(srv.export / path), {ids}, path)
        with Server(dirs=['one', 'two'], squash='501:1000') as srv:
            for d in 'one', 'two': os.chmod(srv.export / d, 0o777)
            c = srv.client()
            make(c, 'one')
            srv.restart(squash='1001:1000')
            c.reconnect().mount()
            make(c, 'two')
            self.assertEqual((owners(srv.export / 'one'), owners(srv.export / 'two')), ({(501, 1000)}, {(1001, 1000)}))

    def test_identity_follows_the_host(self):
        """ACC-02: two addresses squashed to different ids create at once; a session used from another address gets its rules."""
        with Server(dirs=['s', 'ro', 'closed'], exports='{export}/s 127.0.0.1(rw,all_squash,anonuid=1001,anongid=1000) '
                    '127.0.0.2(rw,all_squash,anonuid=1002,anongid=1000)\n{export}/ro 127.0.0.1(rw) 127.0.0.2(ro)\n{export}/closed 127.0.0.1(rw)\n') as srv:
            os.chmod(srv.export / 's', 0o777)
            clients = {n: srv.client(f'host-{n}', source=f'127.0.0.{n}') for n in (1, 2)}
            def create(n):
                c = clients[n]
                fh = c.walk('s')
                for i in range(0, 300, 4):
                    calls = [c.start([PUTFH(fh), CREATE(f'{n}-{i + slot}')], slot=slot) for slot in range(4)]
                    for call in calls: c.finish(call).ok()
            threads = [threading.Thread(target=create, args=[n]) for n in clients]
            for t in threads: t.start()
            for t in threads: t.join()
            self.assertEqual({(p.name[0], p.stat().st_uid) for p in (srv.export / 's').iterdir()}, {('1', 1001), ('2', 1002)})
            self.assertEqual(len(os.listdir(srv.export / 's')), 600)
            a = clients[1]
            ro, closed = a.walk('ro'), a.walk('closed')
            other = a.connect(source='127.0.0.2')
            self.assertEqual([a.at(ro, CREATE('new'), conn=other).status, a.at(closed, conn=other).status], [Status.ROFS, Status.ACCESS])
            a.at(ro, CREATE('new')).ok()

    def test_runs_as_the_squashed_identity(self):
        """ACC-04"""
        os.setgroups([3000])  # barge starts with this supplementary group, which a client must not get
        self.addCleanup(os.setgroups, os.getgroups())
        with Server(squash='501:1000') as srv:
            os.chmod(srv.export, 0o755)
            put(srv.export / 'root', 0, 0, 0o644)
            put(srv.export / 'group', 0, 3000, 0o775, None)
            sticky = put(srv.export / 'sticky', 0, 0, 0o1777, None)
            put(sticky / 'other', 1002, 1002, 0o666)
            names = sorted(os.listdir(srv.export))
            for who, cred in {'AUTH_NONE': Cred(flavor=0), 'root': Cred(0, 0, (0, 3000)), 'the owner': Cred(1002, 1002)}.items():
                c = srv.client(cred=cred)
                root = c.walk('root')
                got = {k: c.call(ops).status for k, ops in {
                    'OPEN for write': [PUTFH(root), OPEN(access=SHARE_WRITE)], 'OPEN create': [PUTROOTFH(), OPEN('new', SHARE_BOTH, create=UNCHECKED)],
                    'CREATE': [PUTROOTFH(), CREATE('new')], 'REMOVE': [PUTROOTFH(), REMOVE('root')], 'RENAME': [PUTROOTFH(), SAVEFH(), RENAME('root', 'new')],
                    'LINK': [PUTFH(root), SAVEFH(), PUTROOTFH(), LINK('new')], "barge's group": [PUTFH(c.walk('group')), CREATE('new')]}.items()}
                with self.subTest(who):
                    self.assertEqual(got, dict.fromkeys(got, Status.ACCESS))
                    self.assertIn(c.at(c.walk('sticky'), REMOVE('other')).status, (Status.ACCESS, Status.PERM))
                    self.assertEqual((sorted(os.listdir(srv.export)), os.listdir(sticky)), (names, ['other']))

    def test_write_drops_set_id_bits(self):
        """ACC-05: as a local write by the squashed identity does."""
        with Server(squash='501:1000') as srv:
            c = srv.client()
            for how in 'open', 'bypass':
                f = put(srv.export / how, 1002, 1000, 0o6775)
                fh = c.walk(how)
                sid = c.open(how, SHARE_WRITE).stateid if how == 'open' else BYPASS
                c.at(fh, WRITE(b'D', sid)).ok()
                with self.subTest(how): self.assertEqual(oct(f.stat().st_mode & 0o7777), oct(0o775))
            source = c.open('open', SHARE_READ)
            for name, op in ('COPY', lambda sid: COPY(source.stateid, sid, 0, 0, 1)), ('ALLOCATE', lambda sid: ALLOCATE(sid, 0, 9)):
                f = put(srv.export / name, 1002, 1000, 0o6775)
                target = c.open(name, SHARE_WRITE)
                c.call(between(source.fh, target.fh, op(target.stateid))).ok()
                with self.subTest(name): self.assertEqual(oct(f.stat().st_mode & 0o7777), oct(0o775))
        with Server() as srv:  # root's own write keeps them
            f, c = put(srv.export / 'f', 1002, 1000, 0o6775), srv.client()
            c.at(c.walk('f'), WRITE(b'D', BYPASS)).ok()
            self.assertEqual(oct(f.stat().st_mode & 0o7777), oct(0o6775))

    def test_chmod_and_utimes_by_a_writer(self):
        """ACC-06: on another user's file, by the class's write bit; a chown is never widened."""
        def seen(p): return p.stat().st_mode & 0o7777, p.stat().st_mtime_ns, p.stat().st_uid
        with Server(squash='501:1000') as srv:
            c = srv.client()
            for attrs in {'mode': 0o660}, {'time_modify_set': 10**18}, {'time_modify_set': None, 'time_access_set': None}:
                for mode in 0o664, 0o644:
                    with self.subTest(attrs=attrs, mode=oct(mode)):
                        f = srv.export / 'f'
                        f.unlink(missing_ok=True)
                        os.utime(put(f, 1002, 1000, mode), (5, 5))
                        old, r = seen(f), c.at(c.walk('f'), SETATTR(attrs))
                        if mode == 0o664: self.assertEqual((r.status, r.value, seen(f) == old), (Status.OK, set(attrs), False))
                        else: self.assertEqual((r.status in (Status.ACCESS, Status.PERM), r.value, seen(f)), (True, set(), old))
            f = put(srv.export / 'g', 1002, 1000, 0o664)
            r = c.at(c.walk('g'), SETATTR({'mode': 0o660, 'owner': '4242'}))
            self.assertEqual((r.status, r.value, f.stat().st_mode & 0o777, f.stat().st_uid), (Status.PERM, {'mode'}, 0o660, 1002))

    def test_requested_owners(self):
        """ACC-07"""
        with Server(squash='501:1000') as srv:
            c = srv.client()
            mine, other = put(srv.export / 'mine', 501, 1000, 0o644), put(srv.export / 'other', 1002, 1000, 0o664)
            for f, attrs, want in ((mine, {'owner': '4242'}, 0), (mine, {'owner': 'art@local', 'owner_group': 'staff@local'}, 0), (mine, {'owner_group': '20'}, 0),
                                   (other, {'owner': '4242'}, Status.PERM), (other, {'owner_group': '1000'}, 0), (other, {'owner': '1002'}, 0)):
                with self.subTest(file=f.name, attrs=attrs):
                    old = f.stat()
                    self.assertEqual(c.at(c.walk(f.name), SETATTR(attrs)).status, want)
                    self.assertEqual((f.stat().st_uid, f.stat().st_gid, f.stat().st_ctime_ns), (old.st_uid, old.st_gid, old.st_ctime_ns))

    def test_connecting_hosts(self):
        """ACC-08: 127.0.0.1 to .3 against the client list or the union of the exports' hosts."""
        def admitted(srv, host):
            with Client(srv.port, source=f'127.0.0.{host}') as c:
                try: return c.result(c.rpc(proc=0)) == b''
                except ConnectionError: return False  # closed, with no reply
        two = '{export}/a 127.0.0.1(rw)\n{export}/b 127.0.0.2(ro)\n'
        with Server(dirs=['a', 'b']) as srv:
            for exports, clients, want in ((None, '127.0.0.1', [1]), (None, '127.0.0.2/31', [2, 3]), (None, 0, [1, 2, 3]), (two, 0, [1, 2]),
                                           (two + '{export}/a *(ro)\n', 0, [1, 2, 3])):
                with self.subTest(exports=exports, clients=clients):
                    srv.restart(exports=exports, clients=clients)
                    self.assertEqual([h for h in (1, 2, 3) if admitted(srv, h)], want)

    def test_mode_checks(self):
        """ACC-12: each class with its own bits, and the opposite bits in the other two."""
        classes = {'owner': (501, 1000, 6), 'group': (1002, 1000, 3), 'other': (1002, 1002, 0)}
        with scratch('/btrfs'), Server(squash='501:1000', delegations=0, verbose=0) as srv:
            c = srv.client()
            mine = put(srv.export / 'mine', 501, 1000, 0o644, b'm' * 8192)
            m, target = c.open('mine', SHARE_BOTH), put(srv.export / 'target', 501, 1000, 0o644)
            t = c.open(target.name, SHARE_BOTH)
            for who, (uid, gid, shift) in classes.items():
                path, sub = put(srv.export / f'f-{who}', uid, gid, 0o666, b'x' * 8192), put(srv.export / f'd-{who}', uid, gid, 0o777, None)
                (sub / 'in').touch()
                os.setxattr(path, 'user.a', b'v')
                f, d = c.open(path.name, SHARE_BOTH), c.walk(sub.name)
                for bits in range(8):
                    mode = 0o777 ^ (7 ^ bits) << shift ^ (bits * 0o111 & ~(7 << shift))
                    for p in path, sub: os.chmod(p, mode)
                    read, write, strict = who == 'owner' or bits & 5, who == 'owner' or bits & 2, bits & 4
                    runs = {'GETATTR': (True, [PUTFH(f.fh), GETATTR('mode')]), 'LOOKUP': (bits & 1, [PUTFH(d), LOOKUP('in')]),
                            'LOOKUPP': (bits & 1, [PUTFH(d), LOOKUPP()]), 'READDIR': (strict, [PUTFH(d), READDIR()]),
                            'OPENATTR, READ': (strict, [PUTFH(f.fh), OPENATTR(), LOOKUP('a'), READ()]),
                            'ALLOCATE': (write, [PUTFH(f.fh), ALLOCATE(f.stateid, 0, 4096)]), 'DEALLOCATE': (write, [PUTFH(f.fh), DEALLOCATE(f.stateid, 0, 4096)]),
                            'CLONE target': (write, between(m.fh, f.fh, CLONE(m.stateid, f.stateid)))}
                    for kind, sid in {'open': f.stateid, **SPECIAL}.items():
                        runs |= {f'{k}, {kind}': (read, ops) for k, ops in {
                            'READ': [PUTFH(f.fh), READ(sid)], 'READ_PLUS': [PUTFH(f.fh), READ_PLUS(sid)], 'SEEK': [PUTFH(f.fh), SEEK(sid, 0)],
                            'COPY source': between(f.fh, t.fh, COPY(sid, t.stateid)), 'CLONE source': between(f.fh, t.fh, CLONE(sid, t.stateid))}.items()}
                    with self.subTest(who, mode=oct(mode)):
                        self.assertEqual({k: Status(c.call(ops).status).name for k, (_, ops) in runs.items()},
                                         {k: 'OK' if may else 'ACCESS' for k, (may, _) in runs.items()})
            self.assertEqual(mine.stat().st_size, 8192)

    def test_after_the_open(self):
        """ACC-13: what an open, a lock and the bypass stateid still allow once the mode has gone."""
        with Server(squash='501:1000', delegations=0) as srv:
            c = srv.client()
            def opened(name, gid, uid, mode):
                p = put(srv.export / name, uid, gid, mode)
                os.setxattr(p, 'user.a', b'v')
                f = c.open(name, SHARE_BOTH)
                lock = c.at(f.fh, LOCK(WRITE_LT, 0, 1, f.stateid, owner='l')).ok().value
                return p, f, {'open': f.stateid, 'lock': lock, 'bypass': BYPASS}
            p, f, sids = opened('own', 1000, 501, 0o644)
            os.chmod(p, 0)
            for (kind, sid), op in itertools.product(sids.items(), (READ, READ_PLUS, lambda s: WRITE(b'new!', s))):
                self.assertEqual(c.at(f.fh, op(sid)).status, Status.OK, kind)
            self.assertEqual(p.read_bytes(), b'new!')
            for ops in [OPEN(owner='again')], [OPENATTR(), LOOKUP('a')], [OPENATTR(), READDIR()]:
                self.assertEqual(c.at(f.fh, *ops).status, Status.ACCESS)
            p, f, sids = opened('group', 1000, 1002, 0o664)
            os.chmod(p, 0o644)
            self.assertEqual({k: c.at(f.fh, WRITE(k.encode().ljust(6), s)).status for k, s in sids.items()}, {'open': 0, 'lock': 0, 'bypass': Status.ACCESS})
            self.assertEqual(p.read_bytes(), b'lock  ')
            put(srv.export / 'exec', 1002, 1002, 0o711)
            self.assertEqual(c.at(c.walk('exec'), READ()).ok().value.data, b'data')
            put(srv.export / 'dir', 501, 1000, 0o300, None)
            self.assertEqual(c.at(c.walk('dir'), READDIR()).status, Status.ACCESS)

    def test_special_writes_ask_the_mode(self):
        """ACC-16: on a file the squashed identity may only read (the other cases are in SpecialStateids)."""
        with Server(squash='501:1000') as srv:
            f, c = put(srv.export / 'f', 1002, 1002, 0o644), srv.client()
            fh = c.walk('f')
            for kind, sid in SPECIAL.items():
                self.assertEqual([c.at(fh, op).status for op in (WRITE(b'new', sid), SETATTR({'size': 0}, sid))], [Status.ACCESS] * 2, kind)
            self.assertEqual(f.read_bytes(), b'data')


class SpecialStateids(Case):
    def test_reads_against_deny_read(self):
        """ACC-15"""
        with Server() as srv:
            (srv.export / 'f').write_bytes(b'data')
            a, b = srv.client('a'), srv.client('b')
            t, f = a.open('t', SHARE_BOTH, create=UNCHECKED), b.open('f', SHARE_WRITE, DENY_READ).fh
            for kind, sid in SPECIAL.items():
                got = {k: a.call(ops).status for k, ops in {
                    'READ': [PUTFH(f), READ(sid)], 'READ_PLUS': [PUTFH(f), READ_PLUS(sid)], 'SEEK': [PUTFH(f), SEEK(sid, 0)],
                    'COPY': between(f, t.fh, COPY(sid, t.stateid)), 'CLONE': between(f, t.fh, CLONE(sid, t.stateid))}.items()}
                if kind == 'bypass' and got['CLONE'] == Status.NOTSUPP: got['CLONE'] = Status.OK  # no reflinks here
                self.assertEqual(got, dict.fromkeys(got, Status.OK if kind == 'bypass' else Status.SHARE_DENIED), kind)

    def test_writes(self):
        """ACC-16"""
        with Server() as srv:
            f = srv.export / 'f'
            for n in 'f', 'g', 'deleg': (srv.export / n).write_bytes(b'data')
            a, b = srv.client('a'), srv.client('b')
            old = a.open('f', SHARE_BOTH)
            a.write(old, b'one!')
            a.close(old)
            def both(sid): return [a.at(old.fh, op).status for op in (WRITE(b'two', sid), SETATTR({'size': 3}, sid))]
            for kind, sid in SPECIAL.items():
                f.write_bytes(b'data')
                self.assertEqual((both(sid), f.read_bytes()), ([0, 0], b'two'), kind)
            f.write_bytes(b'data')
            bad = {'a closed open': old.stateid, 'another file': a.open('g', SHARE_BOTH).stateid, 'another client': b.open('f', SHARE_BOTH).stateid}
            if linux: bad['a delegation'] = a.open('deleg').delegation.stateid
            for kind, sid in bad.items():
                with self.subTest(kind): self.assertEqual((both(sid), f.read_bytes()), ([Status.BAD_STATEID] * 2, b'data'))
            b.at(old.fh, CLOSE(bad['another client'])).ok()
            b.open('f', SHARE_READ, DENY_WRITE, owner='denier')
            for kind, sid in SPECIAL.items(): self.assertEqual((both(sid), f.read_bytes()), ([Status.SHARE_DENIED] * 2, b'data'), kind)


class NamedAttributes(Case):
    def test_disjoint_writes(self):
        with Server(workers=4) as srv:
            (srv.export / 'f').touch()
            c = srv.client()
            fh = attr(c, c.walk('f'), 'race', b'0000')
            for i in range(32):
                data = bytes([i + 1]) * 4
                calls = [c.start([PUTFH(fh), WRITE(data[j:j+1], offset=j)], slot=j) for j in range(4)]
                for call in calls: c.finish(call).ok()
                self.assertEqual(c.at(fh, READ(ANON)).ok().value.data, data)


    @needs_vm
    def test_stored_as_xattrs(self):
        """NAM-01"""
        value = bytes(range(256)) * 4
        for fs, path in itertools.product(('/ext4', '/btrfs'), ('file', 'dir')):
            with self.subTest(fs=fs, on=path), scratch(fs), Server(dirs=['dir']) as srv:
                p = srv.export / path
                if path == 'file': p.touch()
                c = srv.client()
                fh = c.walk(path)
                self.assertEqual(c.getattr(fh, 'named_attr'), {'named_attr': False})
                attr(c, fh, 'com.apple.é', value)
                self.assertEqual(os.getxattr(p, 'user.com.apple.é'), value)
                os.setxattr(p, 'user.x', b'nas')
                os.setxattr(p, 'trusted.y', b'hidden')
                d = c.at(fh, OPENATTR(), GETFH()).ok().value
                self.assertEqual({e.name: e.attrs['size'] for e in c.readdir(d, ['size'])}, {'com.apple.é': 1024, 'x': 3})
                self.assertEqual(c.read(attr(c, fh, 'x')), b'nas')
                self.assertEqual([c.at(d, LOOKUP(n)).status for n in ('y', 'trusted.y', 'user.x')], [Status.NOENT] * 3)
                self.assertEqual([c.at(d, REMOVE('x')).status for _ in range(2)], [Status.OK, Status.NOENT])
                self.assertEqual(sorted(os.listxattr(p)), ['trusted.y', 'user.com.apple.é'])
                self.assertEqual(c.getattr(fh, 'named_attr'), {'named_attr': True})

    @needs_vm
    def test_many_and_long_names(self):
        """NAM-03: attributes set on the server's side are all there for a client, page by page."""
        short, long = {f'attr-{i:02}' for i in range(60)}, {'n' * n for n in (1, 110, 200, 250)}
        for removing in False, True:
            with scratch('/btrfs'), Server() as srv:
                f = srv.export / 'f'
                f.touch()
                names = short if removing else short | long
                for n in names: os.setxattr(f, f'user.{n}', n.encode())
                c = srv.client()
                d, seen, cookie, eof = c.at(c.walk('f'), OPENATTR(), GETFH()).ok().value, [], 0, False
                while not eof:
                    page = c.at(d, READDIR(cookie, ('type', 'rdattr_error'), 600)).ok().value
                    if page.entries: cookie = page.entries[-1].cookie
                    seen, eof = seen + [e.name for e in page.entries], page.eof
                    if removing:
                        for e in page.entries: c.at(d, REMOVE(e.name)).ok()
                with self.subTest('listed', removing=removing): self.assertEqual(sorted(map(len, seen)), sorted(map(len, names)))
                if removing: continue
                for n in sorted(long, key=len):
                    with self.subTest('read and removed by name', length=len(n)):
                        r = c.at(d, LOOKUP(n), READ())
                        self.assertEqual((r.status, c.at(d, REMOVE(n)).status), (0, 0))
                        self.assertEqual(r.value.data, n.encode())

    def test_nverify(self):
        """NAM-06: the Mac's read: the value comes only if the attribute has changed."""
        with Server() as srv:
            (srv.export / 'f').touch()
            c, f = srv.client(), srv.export / 'f'
            fh = c.walk('f')
            a = attr(c, fh, 'a', b'one')
            change = c.getattr(a, 'change')
            ops = [PUTFH(fh), OPENATTR(), LOOKUP('a'), NVERIFY(change), READ()]
            r = c.call(ops)
            self.assertEqual((r.status, r[-1].op), (Status.SAME, Op.NVERIFY))
            while True:  # until the clock that stamps inodes has moved
                c.at(a, WRITE(b'six'), WRITE(b'two')).ok()  # the same value again is no change to ext4
                if c.getattr(fh, 'change') != change: break
            self.assertEqual((c.call(ops).ok().value.data, f.stat().st_size), (b'two', 0))

    def test_size_limits(self):
        """NAM-07: 64 KiB is the end of a value, whatever the filesystem then says; a failed change keeps the old value."""
        with Server() as srv:
            (srv.export / 'f').touch()
            c = srv.client()
            fh = c.walk('f')
            a = attr(c, fh, 'a', b'old')
            for op, at, fits in (('WRITE', 65536, True), ('WRITE', 65537, False), ('WRITE', 2**63 + 1, False), ('WRITE', 2**64 - 1, False),
                                 ('WRITE', 2**64, False), ('SETATTR', 65536, True), ('SETATTR', 65537, False), ('SETATTR', 2**64 - 1, False)):
                with self.case(srv, c, op=op, end=at):
                    c.at(a, SETATTR({'size': 0}), WRITE(b'old')).ok()
                    r = c.at(a, WRITE(b'x', offset=at - 1) if op == 'WRITE' else SETATTR({'size': at}))
                    self.assertIn(r.status, (Status.OK, Status.NOSPC) if fits else (Status.FBIG,))
                    if r.status: self.assertEqual(c.read(a), b'old')

    @needs_vm
    def test_no_space(self):
        """NAM-07: ext4 keeps about 4 KB of attributes in a file."""
        with scratch('/ext4'), Server() as srv:
            (srv.export / 'f').touch()
            c = srv.client()
            a = attr(c, c.walk('f'), 'a', b'k' * 1024)
            for op in WRITE(b'x' * 60000, offset=1024), SETATTR({'size': 61440}):
                self.assertEqual((c.at(a, op).status, c.read(a)), (Status.NOSPC, b'k' * 1024))
            for i in range(100):
                r = c.at(c.walk('f'), OPENATTR(True), OPEN(f's{i}', SHARE_BOTH, create=UNCHECKED), WRITE(b's' * 200, CURRENT), CLOSE())
                if r.status: break
            self.assertEqual((r.status, i > 5), (Status.NOSPC, True))
            self.assertEqual({os.getxattr(srv.export / 'f', f'user.s{j}') for j in range(i)}, {b's' * 200})

    def test_rfc8276(self):
        """NAM-09: each with its full arguments, between two operations that work."""
        with Server() as srv:
            c = srv.client()
            for op, args in ((Op.GETXATTR, enc('n', 'a')), (Op.SETXATTR, enc('wno', 0, 'a', b'v')), (Op.LISTXATTRS, enc('hw', 0, 4096)), (Op.REMOVEXATTR, enc('n', 'a'))):
                self.assertEqual(c.call([PUTROOTFH(), RAW(op, args), GETFH()]), [(Op.PUTROOTFH, 0, None), (op, Status.NOTSUPP, None)])

    def test_stateids(self):
        """NAM-10"""
        with Server() as srv:
            for n in 'f', 'g': (srv.export / n).touch()
            c, other = srv.client('c'), srv.client('other')
            base = c.open('f', SHARE_BOTH)
            for n in 'a', 'b': attr(c, base.fh, n, b'value')
            def opened(who, name, access=SHARE_BOTH, deny=0, owner='o'):
                return who.at(base.fh, OPENATTR(), OPEN(name, access, deny, owner=owner)).ok().value.stateid
            a, own, only = attr(c, base.fh, 'a'), opened(c, 'a'), opened(c, 'a', SHARE_READ, owner='reader')
            def run(sid): return [c.at(a, op).status for op in (READ(sid), WRITE(b'VALUE', sid), SETATTR({'size': 5}, sid))]
            for kind, sid in {'its open': own, **SPECIAL}.items(): self.assertEqual(run(sid), [0, 0, 0], kind)
            c.at(a, WRITE(b'value')).ok()
            gone = opened(c, 'a', owner='gone')
            c.at(a, CLOSE(gone)).ok()
            bad = {'a closed open': gone, "the file's open": base.stateid, "another attribute's open": opened(c, 'b'), "another client's open": opened(other, 'a')}
            def value(): return c.at(a, READ(BYPASS)).ok().value.data
            for kind, sid in bad.items():
                with self.subTest(kind): self.assertEqual((run(sid), value()), ([Status.BAD_STATEID] * 3, b'value'))
                c.at(a, WRITE(b'value')).ok()
            with self.subTest('CLOSE, then the current stateid'):
                for op in READ(CURRENT), WRITE(b'VALUE', CURRENT), SETATTR({'size': 1}, CURRENT):
                    r = c.at(base.fh, OPENATTR(), OPEN('a', SHARE_BOTH, owner='brief'), CLOSE(), op)
                    self.assertEqual((r[-1].op, r.status, value()), (int.from_bytes(op[:4]), Status.BAD_STATEID, b'value'))
            c.at(a, WRITE(b'value')).ok()
            with self.subTest('a read-only open'): self.assertEqual((run(only), value()), ([0, Status.OPENMODE, Status.OPENMODE], b'value'))
            c.at(a, WRITE(b'value')).ok()
            for sid in own, bad["another client's open"]: (other if sid != own else c).at(a, CLOSE(sid)).ok()
            opened(other, 'a', SHARE_READ, DENY_WRITE, owner='denier')
            for kind, sid in SPECIAL.items():
                with self.subTest('against deny WRITE', kind=kind): self.assertEqual((run(sid), value()), ([0, Status.SHARE_DENIED, Status.SHARE_DENIED], b'value'))

    def test_special_writes_in_grace(self):
        """NAM-10: after an instance whose clients denied reads."""
        with Server(lease=5) as srv:
            (srv.export / 'f').touch()
            c = srv.client()
            a = attr(c, c.walk('f'), 'a', b'value')
            c.open('f', SHARE_BOTH, DENY_READ)
            srv.restart()
            c.reconnect().mount(complete=False)
            for kind, sid in SPECIAL.items():
                for what, op in ('WRITE', WRITE(b'VALUE', sid)), ('SETATTR', SETATTR({'size': 1}, sid)):
                    with self.subTest(kind=kind, op=what): self.assertEqual(c.at(a, op).status, Status.GRACE)

    @needs_vm
    def test_special_writes_ask_the_mode(self):
        """NAM-10, ACC-16: the attributes of a file the squashed identity may only read."""
        with Server(squash='501:1000') as srv:
            f = put(srv.export / 'f', 1002, 1002, 0o644)
            os.setxattr(f, 'user.a', b'value')
            c = srv.client()
            a = attr(c, c.walk('f'), 'a')
            for kind, sid in SPECIAL.items():
                self.assertEqual([c.at(a, op).status for op in (WRITE(b'VALUE', sid), SETATTR({'size': 1}, sid))], [Status.ACCESS] * 2, kind)
            self.assertEqual(os.getxattr(f, 'user.a'), b'value')

    @needs_linux
    def test_open_outlives_the_name(self):
        """NAM-12"""
        with Server() as srv:
            f = srv.export / 'f'
            f.touch()
            c = srv.client()
            a = attr(c, c.walk('f'), 'a', b'value')
            sid = c.at(a, OPEN(access=SHARE_BOTH)).ok().value.stateid
            for what, step in ('renamed', lambda: f.rename(srv.export / 'g')), ('unlinked', (srv.export / 'g').unlink):
                step()
                with self.subTest(what):
                    self.assertEqual(c.at(a, READ(sid), WRITE(b'VALUE', sid), READ(sid)).ok().value.data, b'VALUE')
            c.at(a, CLOSE(sid)).ok()
            self.assertEqual(c.at(a).status, Status.STALE)


if __name__ == '__main__':
    unittest.main()
