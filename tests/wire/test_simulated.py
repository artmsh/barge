"""What simulate.py found, one direct check for each; the seeds that found them needed 2 to 40 steps.

Found by it too, and shown elsewhere: an OPEN refused with SHARE_DENIED that empties the file (WP-11), COPY past the end of its
source (NX-01), a restart within one second (RR-12, WP-08), OPEN with deny READ against a delegation (CS-16), a waiting recall
and a new session (DEL-26), SETATTR through a symlink (HX-07)."""
import itertools, os, sys, unittest
from nfs4 import (ALLOCATE, ANON, BYPASS, CLONE, CLOSE, COPY, CREATE, CbReply, DEALLOCATE, DELEGRETURN, DENY_READ, EXCHANGE_ID,
                  FREE_STATEID, Ftype, GETFH, LOCK, LOCKT, LOCKU, OPEN, OPEN_DOWNGRADE, PUTFH, READ, READ_LT, RENAME, SAVEFH, SETATTR,
                  SHARE_BOTH, SHARE_READ, SHARE_WRITE, Server, Status, TEST_STATEID, WRITE, WRITE_LT)

linux = sys.platform == 'linux'
delegations = unittest.skipUnless(linux, 'delegations need Linux leases')


def put(srv, *names, data=b'data'):
    for n in names: (srv.export / n).write_bytes(data)

def between(c, source, target, op): return c.call([PUTFH(source.fh), SAVEFH(), PUTFH(target.fh), op]).status


class Stateids(unittest.TestCase):
    def test_special_ones_write(self):
        """NX-05, NX-07: the target of COPY and CLONE, ALLOCATE and DEALLOCATE take what WRITE takes (RFC 7862 15.1.3, 15.2.3, 15.4.3, 15.13.3)."""
        with Server() as srv:
            put(srv, 'f', 'g', data=bytes(8192))
            c = srv.client()
            f, g = c.open('f'), c.open('g', SHARE_BOTH)
            ops = {'WRITE': lambda sid: c.at(g.fh, WRITE(b'x', sid)).status, 'COPY': lambda sid: between(c, f, g, COPY(f.stateid, sid, 0, 0, 1)),
                   'CLONE': lambda sid: between(c, f, g, CLONE(f.stateid, sid)), 'ALLOCATE': lambda sid: c.at(g.fh, ALLOCATE(sid, 0, 1)).status,
                   'DEALLOCATE': lambda sid: c.at(g.fh, DEALLOCATE(sid, 0, 1)).status}
            for (n, op), (kind, sid) in itertools.product(ops.items(), (('anonymous', ANON), ('bypass', BYPASS))):
                if op(g.stateid) == Status.NOTSUPP: continue
                with self.subTest(n, stateid=kind): self.assertEqual(op(sid), Status.OK)

    def test_seqid(self):
        """LK-05: a seqid the stateid had before is OLD_STATEID, one it has not had yet BAD_STATEID, for every operation (RFC 8881 8.2.2)."""
        with Server() as srv:
            put(srv, 'f', 'g', 'deleg')
            c = srv.client()
            f, g = c.open('f', SHARE_BOTH), c.open('g', SHARE_BOTH)
            g.stateid = c.at(g.fh, OPEN_DOWNGRADE(g.stateid, SHARE_BOTH)).ok().value
            lock = c.at(f.fh, LOCK(READ_LT, 0, 1, f.stateid, owner='l')).ok().value
            lock = c.at(f.fh, LOCKU(0, 1, lock)).ok().value
            cases = {'WRITE': (g.stateid, lambda sid: c.at(g.fh, WRITE(b'x', sid)).status),
                     'COPY target': (g.stateid, lambda sid: between(c, f, g, COPY(f.stateid, sid, 0, 0, 1))),
                     'COPY source': (g.stateid, lambda sid: between(c, g, f, COPY(sid, f.stateid, 0, 0, 1))),
                     'FREE_STATEID': (lock, lambda sid: c.call([FREE_STATEID(sid)]).status)}
            for n, (sid, op) in cases.items():
                for seqid, status in (sid.seqid + 1, Status.BAD_STATEID), (sid.seqid - 1, Status.OLD_STATEID):
                    with self.subTest(n, seqid=seqid - sid.seqid): self.assertEqual(op(sid._replace(seqid=seqid)), status)
            if not linux: return
            d = c.open('deleg')
            future = d.delegation.stateid._replace(seqid=d.delegation.stateid.seqid + 1)
            for n, ask in (('TEST_STATEID', lambda: c.call([TEST_STATEID(future)]).ok().value[0]), ('READ', lambda: c.at(d.fh, READ(future)).status),
                           ('DELEGRETURN', lambda: c.at(d.fh, DELEGRETURN(future)).status)):
                with self.subTest(f'{n} of a delegation', seqid=1): self.assertEqual(ask(), Status.BAD_STATEID)


class Locks(unittest.TestCase):
    def test_one_owner_two_opens(self):
        """LK-08: the locks a lock-owner takes under each open have a stateid of their own (RFC 8881 8.2.1), with that open's mode and life."""
        with Server() as srv:
            put(srv, 'f')
            c = srv.client()
            reader, writer = c.open('f', SHARE_READ, owner='p'), c.open('f', SHARE_BOTH, owner='q')
            first, second = (c.at(f.fh, LOCK(READ_LT, offset, 1, f.stateid, owner='l')).ok().value for offset, f in enumerate((reader, writer)))
            with self.subTest('two stateids'): self.assertNotEqual(first.other, second.other)
            with self.subTest('the mode of its open'): self.assertEqual(c.at(writer.fh, WRITE(b'x', second)).status, Status.OK)
            with self.subTest('the locks of its open'):
                self.assertEqual(c.at(reader.fh, LOCKU(0, 1, first)).status, Status.OK)
                self.assertEqual([c.at(f.fh, CLOSE(f.stateid)).status for f in (writer, reader)], [Status.LOCKS_HELD, Status.OK])

    def test_lockt_type(self):
        """LK-01: LOCKT of a directory is ISDIR, of a symbolic link SYMLINK, as LOCK is (RFC 8881 18.11.3)."""
        with Server() as srv:
            (srv.export / 'd').mkdir()
            (srv.export / 'l').symlink_to('d')
            c = srv.client()
            for n, allowed in ('d', {Status.ISDIR}), ('l', {Status.SYMLINK, Status.INVAL, Status.WRONG_TYPE}):
                with self.subTest(n): self.assertIn(c.at(c.walk(n), LOCKT(WRITE_LT, 0, 1, 'l')).status, allowed)


class Files(unittest.TestCase):
    def test_read_nothing(self):
        """RP-03: READ of 0 bytes is 0 bytes, not at the end, and the connection goes on (RFC 8881 18.22.3)."""
        with Server() as srv:
            put(srv, 'f', data=b'x' * 5000)
            c = srv.client(timeout=2)
            fh = c.walk('f')
            for offset in 0, 4999:
                r = c.at(fh, READ(ANON, offset, 0)).ok().value
                self.assertEqual((r.data, r.eof), (b'', False), offset)
                self.assertEqual(c.at(fh, READ(ANON, offset, 1)).ok().value.data, b'x', offset)

    @(unittest.expectedFailure if linux else lambda test: test)  # a known limit (docs/features.md): Linux 6.12 moves ctime once a clock tick, and barge has no other source
    def test_change_within_a_tick(self):
        """ATT-04: every change moves the change attribute, however soon after the last (RFC 8881 5.8.1.4)."""
        with Server() as srv:
            put(srv, 'f')
            c = srv.client()
            f = c.open('f', SHARE_BOTH)
            seen = []
            for i in range(200):
                c.at(f.fh, WRITE(b'%03d' % i, f.stateid, stable=0)).ok()
                seen.append(c.getattr(f.fh, 'change')['change'])
            self.assertEqual(len(set(seen)), len(seen))

    def test_mode_of_a_symlink(self):
        """ATT-06: SETATTR of a link's mode is done or refused as such; IO is for a broken disk (RFC 8881 15.1.4.6)."""
        with Server() as srv:
            c = srv.client()
            link = c.call([PUTFH(c.root), CREATE('l', Ftype.LNK, target='nowhere'), GETFH()]).ok().value
            self.assertIn(c.at(link, SETATTR({'mode': 0o600})).status, (Status.OK, Status.INVAL, Status.NOTSUPP, Status.ATTRNOTSUPP))


class Clients(unittest.TestCase):
    def test_unconfirmed_reboot(self):
        """RR-03: EXCHANGE_ID with another verifier leaves the client's state alone until CREATE_SESSION confirms it (RFC 8881 18.35.4, case 5)."""
        with Server() as srv:
            put(srv, 'f')
            c, other = srv.client('c'), srv.client('other', mount=False)
            f = c.open('f', SHARE_BOTH, DENY_READ)
            other.compound([EXCHANGE_ID(c.owner, b'rebooted')]).ok()
            self.assertEqual(c.call([]).status, Status.OK)
            self.assertEqual(c.at(f.fh, READ(f.stateid)).ok().value.data, b'data')

    def test_reboot_in_grace(self):
        """RR-07: grace ends with the RECLAIM_COMPLETE of the last recorded client, though it rebooted while it reclaimed."""
        with Server(lease=30) as srv:
            put(srv, 'f')
            c = srv.client('c')
            c.open('f')
            srv.restart()
            c.reconnect().mount(complete=False)
            c.verifier = os.urandom(8)
            c.reconnect().mount()
            self.assertEqual(c.at(c.root, OPEN('f', SHARE_READ, DENY_READ)).status, Status.OK)


@delegations
class Delegations(unittest.TestCase):
    def test_open_for_writing(self):
        """DEL-36: another client's OPEN for writing recalls a read delegation, which promises there is none (RFC 8881 10.4.2)."""
        with Server() as srv:
            put(srv, 'f')
            a, b = srv.client('a'), srv.client('b')
            f = a.open('f')
            r = b.at(b.root, OPEN('f', SHARE_WRITE))
            self.assertEqual(r.status, Status.DELAY)
            self.assertEqual(a.recall(2).stateid, f.delegation.stateid)

    def test_rename_of_nothing(self):
        """DEL-41: RENAME of a missing name onto a delegated file is NOENT and recalls nothing."""
        with Server() as srv:
            put(srv, 'f')
            a, b = srv.client('a'), srv.client('b')
            f = a.open('f')
            self.assertEqual(b.call([PUTFH(b.root), SAVEFH(), PUTFH(b.root), RENAME('missing', 'f')]).status, Status.NOENT)
            self.assertEqual((a.call([TEST_STATEID(f.delegation.stateid)]).ok().value, a.callbacks), ([Status.OK], []))

    def test_badhandle_for_another_file(self):
        """DEL-20: BADHANDLE frees the delegation it answers for, not one whose recall was accepted (0) and that can still be returned."""
        with Server() as srv:
            put(srv, 'gone', 'other')
            c = srv.client()
            gone, other = c.open('gone'), c.open('other')
            c.cb_script.extend([CbReply(), CbReply(recall=Status.BADHANDLE)])
            os.unlink(srv.export / 'gone')
            self.assertEqual(c.recall().stateid, gone.delegation.stateid)
            (srv.export / 'other').chmod(0o600)
            self.assertEqual(c.recall().stateid, other.delegation.stateid)
            srv.wait_log('CB_COMPOUND status 10001')
            self.assertEqual(c.at(gone.fh, DELEGRETURN(gone.delegation.stateid)).status, Status.OK)


if __name__ == '__main__':
    unittest.main()
