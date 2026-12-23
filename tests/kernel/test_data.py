"""The data path through a Linux NFS client: WP-14, NX-02 in docs/qa/scenarios.md.

    tools/vm/run.py DIR 'BARGE=/host/... TMPDIR=/ext4 python3 -m unittest discover -s /host/.../tests/kernel'"""
import contextlib, errno, os, re, socket, subprocess, sys, tempfile, threading, unittest
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[1] / 'wire'))
from nfs4 import Server  # noqa: E402

MIB = 1 << 20


def setUpModule():
    if sys.platform != 'linux' or os.geteuid() or socket.gethostname() != 'barge-vm':
        raise unittest.SkipTest('kernel mounts only in the throwaway guest (tools/vm)')


@contextlib.contextmanager
def mounted(srv, vers='4.2', options='', path=''):
    with tempfile.TemporaryDirectory(prefix='mnt-', dir='/run') as at:
        subprocess.run(['mount', '-t', 'nfs4', '-o', f'vers={vers},port={srv.port},soft,timeo=50,nosharecache{options}',
                        f'127.0.0.1:/{path}', at], check=True)
        try: yield Path(at)
        finally: subprocess.run(['umount', at], check=True)


class Data(unittest.TestCase):
    def test_exclusive_create(self):
        """WP-14: O_CREAT|O_EXCL makes a file once, and of two mounts racing for a name exactly one wins."""
        new = os.O_CREAT | os.O_EXCL | os.O_WRONLY
        with Server() as srv:
            for vers in '4.1', '4.2':
                with self.subTest(vers=vers), mounted(srv, vers) as a, mounted(srv, vers) as b:
                    os.close(os.open(a / f'new{vers}', new, 0o640))
                    self.assertEqual((srv.export / f'new{vers}').stat().st_mode & 0o7777, 0o640)
                    for m in a, b:
                        with self.assertRaises(FileExistsError): os.open(m / f'new{vers}', new)
                    won, start = {a: [], b: []}, threading.Barrier(2)
                    def race(m):
                        for i in range(200):
                            start.wait(30)
                            try: os.close(os.open(m / f'race{vers}-{i}', new, 0o644)); won[m].append(i)
                            except OSError as e:
                                if e.errno != errno.EEXIST: won[m].append(e)
                    racers = [threading.Thread(target=race, args=[m]) for m in won]
                    for t in racers: t.start()
                    for t in racers: t.join()
                    self.assertEqual(sorted(won[a] + won[b], key=str), sorted(range(200), key=str))

    def test_copy_and_punch(self):
        """NX-02: "cp of a 128 MiB file" is 32 COPYs at 4.2 and WRITEs at 4.1; fallocate -p zeroes the range and frees its blocks."""
        data = os.urandom(128 * MIB)
        with Server() as srv:
            (srv.export / 'source').write_bytes(data)
            for vers in '4.2', '4.1':
                with self.subTest(cp=vers), mounted(srv, vers) as m:
                    seen = len(srv.log)
                    done = subprocess.run(['cp', m / 'source', m / f'copy{vers}'], capture_output=True, text=True)
                    self.assertEqual((done.returncode, done.stderr), (0, ''))
                    log = srv.log[seen:]
                    ran = {op: len(re.findall(rf'^\[\d+\]   {op} "', log, re.M)) for op in ('COPY', 'READ', 'WRITE')}
                    if vers == '4.2': self.assertEqual(ran, dict(COPY=32, READ=0, WRITE=0))
                    else: self.assertEqual((ran['COPY'], ran['WRITE'] >= 128), (0, True), ran)
                    self.assertTrue((srv.export / f'copy{vers}').read_bytes() == data)
            with self.subTest('fallocate -p'), mounted(srv) as a:
                path = srv.export / 'source'
                os.sync()
                before = path.stat().st_blocks
                subprocess.run(['fallocate', '-p', '-o', str(MIB), '-l', str(2 * MIB), a / 'source'], check=True)
                with mounted(srv) as b, open(b / 'source', 'rb') as f: self.assertTrue(f.read(4 * MIB) == data[:MIB] + bytes(2 * MIB) + data[3 * MIB:4 * MIB])
                # the hole can cost ext4 one block of its own, for a longer list of extents
                self.assertIn(((before - path.stat().st_blocks) * 512, path.stat().st_size), ((2 * MIB, len(data)), (2 * MIB - 4 * 1024, len(data))))


if __name__ == '__main__':
    unittest.main()
