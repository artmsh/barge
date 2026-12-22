"""A walk through barge over the wire, which also proves nfs4.py: BARGE=path/to/barge python3 -m unittest discover -s tests/wire"""
import os, sys, unittest
from nfs4 import (ACCESS, ALLOCATE, ANSWERED, CLAIM_PREVIOUS, CLONE, CLOSE, COMMIT, COPY, CREATE, CURRENT, CbReply, Cred,
                  DEALLOCATE, DELEGRETURN, DESTROY_CLIENTID, EXCLUSIVE4_1, FREE_STATEID, Ftype, GETATTR, GETFH, GUARDED, LINK,
                  LOCK, LOCKT, LOCKU, LOOKUP, LOOKUPP, NVERIFY, NfsError, OPEN, OPENATTR, OPEN_DOWNGRADE, Op, PUTFH, PUTROOTFH,
                  RAW, READ, READDIR, READLINK, READ_LT, READ_PLUS, REMOVE, RENAME, RESTOREFH, RpcError, SAVEFH, SECINFO,
                  SECINFO_NO_NAME, SEEK, SETATTR, SHARE_BOTH, SHARE_READ, SHARE_WRITE, SeqFlag, Server, Status, TEST_STATEID,
                  TO_EOF, Time, UNCHECKED, UNSTABLE, VERIFY, WRITE, WRITE_LT)

linux = sys.platform == 'linux'


class Smoke(unittest.TestCase):
    def test_mount(self):
        with Server(slots=8) as srv:
            c = srv.client('mount', cred=Cred(501, 20, (12, 61)))
            self.assertEqual(c.at(c.root, GETATTR('type', 'lease_time')).ok().value, {'type': Ftype.DIR, 'lease_time': 90})
            attrs, st = c.getattr(c.root), os.stat(srv.export)
            self.assertEqual(list(attrs), ANSWERED)
            self.assertEqual((attrs['fileid'], attrs['mode'], attrs['owner'], attrs['time_modify'].ns),
                             (st.st_ino, st.st_mode & 0o7777, str(st.st_uid), st.st_mtime_ns))
            self.assertEqual(attrs['filehandle'], c.root)
            self.assertEqual(c.call([], slot=7).sequence.highest, 7)
            self.assertEqual(c.call([], slot=8).status, Status.BADSLOT)
            self.assertEqual(c.compound([DESTROY_CLIENTID(c.clientid)]).status, Status.CLIENTID_BUSY)
            c.unmount()
            self.assertEqual(c.reconnect().call([PUTROOTFH()]).status, Status.BADSESSION)

    def test_rpc(self):
        with Server() as srv:
            c = srv.client(minor=1)
            self.assertEqual(c.result(c.rpc(proc=0)), b'')
            for how, error in ((dict(prog=100005), 'PROG_UNAVAIL'), (dict(vers=3), 'PROG_MISMATCH'), (dict(proc=2), 'PROC_UNAVAIL')):
                with self.assertRaisesRegex(RpcError, error): c.result(c.rpc(**how))
            with self.assertRaisesRegex(RpcError, 'GARBAGE_ARGS'): c.call([PUTROOTFH()], count=3)
            self.assertEqual(c.call([PUTROOTFH(), GETFH()], fragment=7, tag=b'tag').ok().tag, b'tag')
            self.assertEqual(c.compound([PUTROOTFH()], minor=0).status, Status.MINOR_VERS_MISMATCH)
            r = c.call([PUTROOTFH(), RAW(99), GETFH()])
            self.assertEqual(r, [(Op.PUTROOTFH, 0, None), (Op.ILLEGAL, Status.OP_ILLEGAL, None)])
            srv.pause()
            late = c.start([PUTROOTFH()])
            with self.assertRaises(TimeoutError): c.finish(late, 0.2)
            srv.resume()
            c.finish(late).ok()
            srv.kill()
            with self.assertRaises(ConnectionError): c.call([PUTROOTFH()])

    def test_files(self):
        data = os.urandom((1 << 20) + 1)
        with Server() as srv:
            c = srv.client()
            c.at(c.root, CREATE('dir', attrs={'mode': 0o750})).ok()
            f = c.open('dir/new', SHARE_BOTH, create=GUARDED, attrs={'mode': 0o640})
            self.assertEqual((f.attrset, f.delegation), ({'mode'}, None))
            wrote = c.write(f, data[:1 << 20], stable=UNSTABLE)
            c.write(f, data[1 << 20:], 1 << 20)
            self.assertEqual(c.at(f.fh, COMMIT()).ok().value, wrote.verifier)
            self.assertEqual(c.read(f), data)
            self.assertEqual((srv.export / 'dir/new').read_bytes(), data)
            with self.assertRaises(NfsError) as failed: c.open('dir/new', SHARE_BOTH, create=GUARDED)
            self.assertEqual(failed.exception.status, Status.EXIST)
            c.close(f)
            self.assertEqual(c.at(f.fh, READ(f.stateid)).status, Status.BAD_STATEID)
            moved = c.call([PUTFH(c.walk('dir')), SAVEFH(), PUTROOTFH(), RENAME('new', 'old')]).ok().value
            self.assertNotEqual(moved.target.before, moved.target.after)
            self.assertEqual(c.walk('old'), f.fh)
            self.assertEqual(c.at(c.root, LOOKUP('dir'), LOOKUP('new'), GETFH()),
                             [(Op.PUTFH, 0, None), (Op.LOOKUP, 0, None), (Op.LOOKUP, Status.NOENT, None)])
            c.at(c.root, REMOVE('old')).ok()
            self.assertEqual(os.listdir(srv.export), ['dir'])
            self.assertEqual(c.at(f.fh).status, Status.STALE)

    def test_setattr(self):
        with Server() as srv:
            c = srv.client()
            (srv.export / 'f').write_bytes(b'x' * 100)
            fh, when = c.walk('f'), Time(1234567890, 123456789)
            want = {'size': 7, 'mode': 0o604, 'time_access_set': (0, 1), 'time_modify_set': when.ns}
            self.assertEqual(c.at(fh, SETATTR(want)).ok().value, set(want))
            self.assertEqual(c.getattr(fh, 'size', 'mode', 'time_access', 'time_modify'),
                             {'size': 7, 'mode': 0o604, 'time_access': (0, 1), 'time_modify': when})
            self.assertEqual(os.stat(srv.export / 'f').st_mtime_ns, when.ns)

    def test_time_before_1970(self):
        with Server() as srv:
            c = srv.client()
            r = c.at(c.root, SETATTR({'time_modify_set': (-5, 0)}), GETATTR('time_modify')).ok()
            self.assertEqual((os.stat(srv.export).st_mtime, r.value), (-5, {'time_modify': (-5, 0)}))

    def test_exports(self):
        with Server(dirs=['rw', 'ro/deep'], exports='{export}/rw *(rw)\n{export}/ro/deep *(ro)\n') as srv:
            c = srv.client()
            self.assertEqual({e.name for e in c.readdir(c.root)}, {'rw', 'ro'})
            c.at(c.walk('rw'), CREATE('new')).ok()
            self.assertEqual(c.at(c.walk('ro/deep'), CREATE('new')).status, Status.ROFS)

    def test_readdir(self):
        names = {f'file-{i:03}-é' for i in range(300)}
        with Server() as srv:
            for n in names: (srv.export / n).touch()
            c = srv.client()
            pages = list(c.pages(c.root, ('fileid', 'filehandle'), maxcount=4096))
            entries = [e for p in pages for e in p.entries]
            self.assertGreater(len(pages), 5)
            self.assertEqual((len(entries), {e.name for e in entries}), (300, names))
            self.assertEqual(entries[42].attrs['filehandle'], c.walk(entries[42].name))
            self.assertEqual(entries[42].attrs['fileid'], os.stat(srv.export / entries[42].name).st_ino)
            self.assertEqual(c.at(c.root, READDIR(maxcount=40)).status, Status.TOOSMALL)

    def test_lock_conflict(self):
        with Server() as srv:
            a, b = srv.client('a'), srv.client('b')
            fa, fb = a.open('f', SHARE_BOTH, create=UNCHECKED), b.open('f', SHARE_BOTH)
            sid = a.at(fa.fh, LOCK(WRITE_LT, 10, 20, fa.stateid, owner='la')).ok().value
            r = b.at(fb.fh, LOCK(READ_LT, 0, TO_EOF, fb.stateid, owner='lb'))
            self.assertEqual((r.status, vars(r.value)), (Status.DENIED, dict(offset=10, length=20, type=WRITE_LT,
                                                                             clientid=a.clientid, owner='la')))
            self.assertEqual(b.at(fb.fh, LOCKT(WRITE_LT, 0, 11, 'lb')).status, Status.DENIED)
            b.at(fb.fh, LOCKT(WRITE_LT, 0, 10, 'lb')).ok()
            self.assertEqual(a.at(fa.fh, CLOSE(fa.stateid)).status, Status.LOCKS_HELD)
            freed = a.at(fa.fh, LOCKU(0, TO_EOF, sid)).ok().value
            self.assertEqual(freed, (sid.seqid + 1, sid.other))
            b.at(fb.fh, LOCK(READ_LT, 0, TO_EOF, fb.stateid, owner='lb')).ok()
            self.assertEqual(a.call([TEST_STATEID(freed, sid, fb.stateid)]).ok().value,
                             [Status.OK, Status.OLD_STATEID, Status.BAD_STATEID])
            a.call([FREE_STATEID(freed)]).ok()

    def test_retry(self):
        with Server() as srv:
            c = srv.client()
            first = c.at(c.root, CREATE('kept'), cachethis=True).ok()
            self.assertEqual(c.resend().raw, first.raw)
            self.assertEqual(c.reconnect().resend().raw, first.raw)
            c.at(c.root, CREATE('not-kept')).ok()
            self.assertEqual(c.resend(), [(Op.PUTFH, Status.RETRY_UNCACHED_REP, None)])
            used = c.seqids[0]
            self.assertEqual(c.at(c.root, CREATE('other'), seqid=used).status, Status.SEQ_FALSE_RETRY)
            self.assertEqual(c.at(c.root, CREATE('other'), seqid=used + 2).status, Status.SEQ_MISORDERED)
            self.assertEqual({e.name for e in c.readdir(c.root)}, {'kept', 'not-kept'})
            calls = [c.start([PUTROOTFH(), GETFH()], slot=s) for s in range(4)]
            self.assertEqual({c.finish(call).ok().value for call in reversed(calls)}, {c.root})

    def test_operations(self):
        """The operations the other tests leave out."""
        with Server() as srv:
            c = srv.client()
            f = c.open('f', SHARE_BOTH, create=EXCLUSIVE4_1, attrs={'mode': 0o644}, verifier=b'verifier')
            c.write(f, b'a' * 65536)
            self.assertEqual(c.at(f.fh, ACCESS(0x1f)).ok().value.access, 0xd | 0x10)
            self.assertEqual(c.at(f.fh, SECINFO_NO_NAME()).ok().value, [1])
            self.assertEqual(c.at(c.root, SECINFO('f')).ok().value, [1])
            self.assertEqual(c.at(c.root, SAVEFH(), PUTFH(f.fh), RESTOREFH(), GETFH()).ok().value, c.root)
            c.call([PUTFH(f.fh), SAVEFH(), PUTFH(c.root), LINK('hard')]).ok()
            self.assertEqual(c.getattr(f.fh, 'numlinks'), {'numlinks': 2})
            self.assertEqual(c.at(c.root, CREATE('soft', Ftype.LNK, target='f'), READLINK()).ok().value, 'f')
            self.assertEqual(c.at(c.root, CREATE('dir'), LOOKUPP(), GETFH()).ok().value, c.root)
            self.assertEqual(c.at(f.fh, VERIFY({'size': 65536}), NVERIFY({'size': 65536})).status, Status.SAME)
            self.assertEqual(c.at(f.fh, VERIFY({'size': 1})).status, Status.NOT_SAME)
            # RFC 7862
            self.assertEqual(vars(c.at(f.fh, SEEK(f.stateid, 5)).ok().value), dict(eof=False, offset=5))
            self.assertEqual(vars(c.at(f.fh, READ_PLUS(f.stateid, 65530, 10)).ok().value), dict(eof=True, contents=[(65530, b'a' * 6)]))
            g = c.open('g', SHARE_BOTH, create=UNCHECKED, attrs={'size': 0})
            copied = c.call([PUTFH(f.fh), SAVEFH(), PUTFH(g.fh), COPY(f.stateid, g.stateid)]).ok().value
            self.assertEqual((copied.count, copied.callback, c.read(g)), (65536, [], b'a' * 65536))
            self.assertIn(c.call([PUTFH(f.fh), SAVEFH(), PUTFH(g.fh), CLONE(f.stateid, g.stateid)]).status, (Status.OK, Status.NOTSUPP))
            for op in ALLOCATE(g.stateid, 0, 131072), DEALLOCATE(g.stateid, 0, 65536):
                self.assertEqual(c.at(g.fh, op).status, Status.OK if linux else Status.NOTSUPP)
            if linux: self.assertEqual(c.at(g.fh, READ_PLUS(g.stateid)).ok().value.contents[0], (0, 131072))
            # an attribute directory, and the current stateid
            c.at(f.fh, OPENATTR(True), OPEN('attr', SHARE_BOTH, create=UNCHECKED), WRITE(b'value', CURRENT), CLOSE()).ok()
            self.assertEqual(c.at(f.fh, OPENATTR(), LOOKUP('attr'), READ()).ok().value.data, b'value')
            listed = {e.name: e.attrs for e in c.at(f.fh, OPENATTR(), READDIR(attrs=['type', 'size'])).ok().value.entries}  # macOS adds its own
            self.assertEqual(listed['attr'], {'type': Ftype.NAMEDATTR, 'size': 5})
            down = c.at(f.fh, OPEN_DOWNGRADE(f.stateid, SHARE_READ)).ok().value
            self.assertEqual(c.at(f.fh, WRITE(b'', down)).status, Status.OPENMODE)

    @unittest.skipUnless(linux, 'delegations need Linux leases')
    def test_delegation(self):
        with Server() as srv:
            (srv.export / 'f').write_bytes(b'old')
            a, b = srv.client('a'), srv.client('b', minor=1)
            f = a.open('f')
            self.assertEqual((f.delegation.type, f.delegation.recall, f.delegation.ace[-1]), (1, False, 'EVERYONE@'))
            a.cb_script.append(CbReply(sequence=Status.DELAY))
            w = b.open('f', SHARE_WRITE)
            self.assertEqual(b.at(w.fh, WRITE(b'new', w.stateid)).status, Status.DELAY)
            first, again = a.recall(), a.recall()
            self.assertEqual((first.stateid, first.fh, first.minor, first.session), (f.delegation.stateid, f.fh, 2, a.session))
            self.assertEqual(again.seqid, first.seqid)  # CB_SEQUENCE said DELAY, so its slot did not move
            self.assertGreater(again.time - first.time, 0.09)
            a.at(f.fh, DELEGRETURN(f.delegation.stateid)).ok()
            b.write(w, b'new')
            self.assertEqual(a.read(f), b'new')
            with self.assertRaises(TimeoutError): a.recall(0.2)

    @unittest.skipUnless(linux, 'delegations need Linux leases')
    def test_back_channel(self):
        with Server() as srv:
            for n in 'fg': (srv.export / n).touch()
            a, mac, b = srv.client('a'), srv.client('mac', domain='apple.com'), srv.client('b')
            f, g = a.open('f'), mac.open('g')
            for c in a, mac: c.reconnect()
            srv.wait_log('connection closed', 2)
            self.assertEqual(a.call([]).sequence.flags, SeqFlag.CB_PATH_DOWN)
            self.assertEqual(mac.call([]).sequence.flags, 0)  # a Mac is not told
            self.assertEqual(b.at(b.root, REMOVE('f')).status, Status.DELAY)
            self.assertEqual(vars(a.bind()), dict(session=a.session, direction=3, rdma=False))
            self.assertEqual(a.call([]).sequence.flags, 0)
            self.assertEqual(a.recall().stateid, f.delegation.stateid)
            a.at(f.fh, DELEGRETURN(f.delegation.stateid)).ok()
            b.at(b.root, REMOVE('f')).ok()
            b.at(b.root, REMOVE('g'))  # nowhere to recall it, so it is revoked
            self.assertEqual(mac.call([TEST_STATEID(g.delegation.stateid)]).ok().value, [Status.DELEG_REVOKED])

    def test_restart(self):
        with Server(lease=5) as srv:
            (srv.export / 'f').write_bytes(b'data')
            a, b = srv.client('a'), srv.client('b')
            f = a.open('f')
            b.close(b.open('f'))
            srv.restart()
            self.assertEqual(a.reconnect().call([PUTROOTFH()]).status, Status.BADSESSION)
            for c in a, b.reconnect(): c.mount(complete=False)
            self.assertEqual(a.call([]).sequence.flags, SeqFlag.RESTART_RECLAIM_NEEDED)
            self.assertEqual(a.at(a.root, OPEN('f')).status, Status.GRACE)
            stranger = srv.client('stranger', complete=False)
            self.assertEqual(stranger.at(f.fh, OPEN(claim=CLAIM_PREVIOUS)).status, Status.RECLAIM_BAD)
            f.stateid = a.at(f.fh, OPEN(claim=CLAIM_PREVIOUS)).ok().value.stateid  # and the handle outlived the restart
            self.assertEqual(a.read(f), b'data')
            a.reclaim_complete()
            self.assertEqual(a.call([]).sequence.flags, 0)
            self.assertEqual(a.at(f.fh, OPEN(claim=CLAIM_PREVIOUS)).status, Status.NO_GRACE)
            self.assertEqual(a.at(f.fh, LOCK(READ_LT, 0, 1, f.stateid, owner='l')).status, Status.GRACE)
            b.reclaim_complete()  # the last of the recorded clients: grace ends early
            a.at(f.fh, LOCK(READ_LT, 0, 1, f.stateid, owner='l')).ok()


if __name__ == '__main__':
    unittest.main()
