"""State through a Linux NFS client: CS-25, LK-07, RR-19, DEL-13 in docs/qa/scenarios.md.

    tools/vm/run.py DIR 'BARGE=/host/... TMPDIR=/ext4 python3 -m unittest discover -s /host/.../tests/kernel'"""
import contextlib, fcntl, multiprocessing, os, socket, struct, subprocess, sys, tempfile, threading, time, unittest
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[1] / 'wire'))
from nfs4 import LOCK, LOCKT, LOCKU, SHARE_BOTH, Server, Status, TO_EOF, WRITE_LT  # noqa: E402

MIB = 1 << 20


def setUpModule():
    if sys.platform != 'linux' or os.geteuid() or socket.gethostname() != 'barge-vm':
        raise unittest.SkipTest('kernel mounts only in the throwaway guest (tools/vm)')


@contextlib.contextmanager
def mounted(port, options='vers=4.2'):
    """The mount point; umount must succeed within 5 s."""
    with tempfile.TemporaryDirectory(prefix='mnt-', dir='/run') as at:
        subprocess.run(['mount', '-t', 'nfs4', '-o', f'{options},port={port},soft,timeo=300,nosharecache', '127.0.0.1:/', at], check=True)
        try: yield Path(at)
        except BaseException: subprocess.run(['umount', '-fl', at]); raise
        subprocess.run(['umount', at], check=True, timeout=5)


class Proxy:
    """A port in front of the server whose connections reset() ends with a TCP reset."""
    def __init__(self, port):
        self.server, self.socks, self.listener = port, [], socket.create_server(('127.0.0.1', 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()
    def __enter__(self): return self
    def __exit__(self, *_): self.listener.close(); self.reset()
    def _accept(self):
        with contextlib.suppress(OSError):
            while True:
                pair = self.listener.accept()[0], socket.create_connection(('127.0.0.1', self.server))
                self.socks += pair
                for ends in pair, pair[::-1]: threading.Thread(target=self._pump, args=ends, daemon=True).start()
    def _pump(self, source, target):
        with contextlib.suppress(OSError):
            while data := source.recv(1 << 16): target.sendall(data)
        for s in source, target:
            with contextlib.suppress(OSError): s.shutdown(socket.SHUT_RDWR)
    def reset(self):
        socks, self.socks = self.socks, []
        for s in socks:
            with contextlib.suppress(OSError):
                s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                s.shutdown(socket.SHUT_RD)  # wakes the thread that reads it, which would keep it open
            s.close()


FILES = {}  # test_restart's, in the process that uses them


def use_files(m, data):
    for n, mode in ('read', 'rb'), ('lock', 'r+b'), ('new', 'wb'): FILES[n] = open(m / n, mode, buffering=0)
    FILES['start'] = FILES['read'].read(MIB)
    fcntl.lockf(FILES['lock'], fcntl.LOCK_EX | fcntl.LOCK_NB)
    FILES['new'].write(data)
    os.posix_fadvise(FILES['new'].fileno(), 0, 0, os.POSIX_FADV_DONTNEED)  # starts to write it back


def use_files_on(data):
    """Go on with all three; what the reader has read in all."""
    FILES['new'].write(data)
    os.fsync(FILES['new'].fileno())
    FILES['lock'].write(b'under the lock')
    os.fsync(FILES['lock'].fileno())
    os.posix_fadvise(FILES['read'].fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
    return FILES['start'] + b''.join(iter(lambda: FILES['read'].read(MIB), b''))


def close_files():
    for n in 'read', 'lock', 'new': FILES[n].close()


class State(unittest.TestCase):
    def test_removed_on_the_server(self):
        """CS-25: a process goes on using a file with dirty pages, and one it only reads, after rm on the server."""
        with Server() as srv, mounted(srv.port) as m:
            data = os.urandom(8 * MIB)
            for n in 'rw', 'ro': (srv.export / n).write_bytes(data)
            with open(m / 'rw', 'r+b', buffering=0) as rw, open(m / 'ro', 'rb', buffering=0) as ro:
                self.assertEqual(ro.read(10), data[:10])
                rw.write(b'x' * 65536)
                for n in 'rw', 'ro': (srv.export / n).unlink()
                self.assertTrue(os.pread(rw.fileno(), MIB, 6 * MIB) == os.pread(ro.fileno(), MIB, 6 * MIB) == data[6 * MIB:7 * MIB])
                os.pwrite(rw.fileno(), b'y' * 65536, 4 * MIB)
                os.fsync(rw.fileno())
                os.posix_fadvise(rw.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
                self.assertEqual([os.pread(rw.fileno(), 65536, at) for at in (0, 4 * MIB)], [b'x' * 65536, b'y' * 65536])

    def test_locks(self):
        """LK-07: fcntl locks reach the server, and a blocked F_SETLKW returns once another client has unlocked."""
        with ThreadPoolExecutor() as pool, Server() as srv:
            wire = srv.client('wire')
            for vers in '4.1', '4.2':
                (srv.export / vers).write_bytes(b'data')
                with self.subTest(vers=vers), mounted(srv.port, f'vers={vers}') as m, open(m / vers, 'r+b') as f:
                    w = wire.open(vers, SHARE_BOTH)
                    fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB, 10, 5)
                    r = wire.at(w.fh, LOCKT(WRITE_LT, 0, TO_EOF, 'w'))
                    self.assertEqual((r.status, r.value.offset, r.value.length, r.value.type), (Status.DENIED, 5, 10, WRITE_LT))
                    fcntl.lockf(f, fcntl.LOCK_UN)
                    held = wire.at(w.fh, LOCK(WRITE_LT, 0, TO_EOF, w.stateid, owner='w')).ok().value
                    with self.assertRaises(BlockingIOError): fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    refused = srv.log.count('-> denied by')
                    waiting = pool.submit(fcntl.lockf, f, fcntl.LOCK_EX)
                    srv.wait_log('-> denied by', refused + 1)
                    self.assertFalse(waiting.done())
                    wire.at(w.fh, LOCKU(0, TO_EOF, held)).ok()
                    waiting.result(20)
                    self.assertEqual(wire.at(w.fh, LOCKT(WRITE_LT, 0, 1, 'w')).status, Status.DENIED)

    def test_restart(self):
        """RR-19: kill -9 under a reader, a writer with uncommitted data and a lock holder: nobody notices."""
        old, new = os.urandom(8 * MIB), os.urandom(32 * MIB)
        with Server(lease=10) as srv, mounted(srv.port) as m:
            for n in 'read', 'lock': (srv.export / n).write_bytes(old)
            # the files are open in another process: here, starting barge again would fork, and the child's close waits for the server
            with ProcessPoolExecutor(1, multiprocessing.get_context('fork')) as user:
                user.submit(use_files, m, new[:16 * MIB]).result(30)
                srv.wait_log('  WRITE "/new"')
                srv.restart()
                self.assertTrue(user.submit(use_files_on, new[16 * MIB:]).result(60) == old)
                self.assertTrue((srv.export / 'new').read_bytes() == new)
                self.assertEqual((srv.export / 'lock').read_bytes()[:14], b'under the lock')
                wire = srv.client('wire')
                self.assertEqual(wire.at(wire.walk('lock'), LOCKT(WRITE_LT, 0, 1, 'w')).status, Status.DENIED)
                user.submit(close_files).result(30)
                wire.at(wire.walk('lock'), LOCKT(WRITE_LT, 0, 1, 'w')).ok()

    def test_server_changes_a_delegated_file(self):
        """DEL-13: append, chmod, rename over and rm on the server are done in 2 s and seen by the next access; also after a TCP reset."""
        def append(p):
            with open(p, 'ab') as f: f.write(b'+')
        changes = {'append': (append, b'old+'), 'chmod': (lambda p: p.chmod(0o604), 0o604),
                   'rename over': (lambda p: p.with_name(p.name + '.new').rename(p), b'new'), 'rm': (Path.unlink, None)}
        def look(path, name):
            """Open, read and close, as each process does; None when it is gone."""
            try:
                with open(path, 'rb') as f: return os.fstat(f.fileno()).st_mode & 0o777 if name == 'chmod' else f.read()
            except FileNotFoundError: return None
        for options in 'vers=4.1', 'vers=4.2', 'vers=4.2,nconnect=4':
            with self.subTest(options), Server() as srv, Proxy(srv.port) as proxy, mounted(proxy.port, options) as m:
                for round in 'connected', 'after a reset':
                    names = {n: f'{n} {round}'.replace(' ', '-') for n in changes}
                    for f in names.values(): (srv.export / f).write_bytes(b'old'); (srv.export / f'{f}.new').write_bytes(b'new')
                    if round == 'after a reset':
                        bound = srv.log.count('this connection is the backchannel now')
                        proxy.reset()
                        end = time.monotonic() + 20  # SEQUENCE says that the back channel is gone once barge has closed the old connection
                        while srv.log.count('this connection is the backchannel now') == bound and time.monotonic() < end: os.statvfs(m); time.sleep(0.01)
                        srv.wait_log('this connection is the backchannel now', bound + 1, 0)
                    for n, (change, expected) in changes.items():
                        with self.subTest(n, round=round):
                            path = srv.export / names[n]
                            look(m / names[n], n)
                            self.assertTrue(f'OPEN "/{names[n]}": read delegation' in srv.log, 'no delegation')
                            began = time.monotonic()
                            change(path)
                            took = time.monotonic() - began
                            srv.wait_log(f'DELEGRETURN "/{names[n]}', timeout=2)
                            self.assertEqual(look(m / names[n], n), expected)
                            self.assertLess(took, 2)


if __name__ == '__main__':
    unittest.main()
