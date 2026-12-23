"""The Linux NFS client against barge: the kernel rows of docs/qa/scenarios.md in MNT, DIR and ATT.

    tools/vm/run.py DIR 'BARGE=/host/barge TMPDIR=/ext4 python3 -m unittest discover -s tests/kernel'

It mounts NFS on loopback, so it runs only as root in the throwaway guest: an NFS client's bugs take the machine down."""
import os, socket, subprocess, sys, tempfile, threading, time, unittest
from contextlib import contextmanager
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parent.parent / 'wire'))
from nfs4 import Server

def setUpModule():
    if not (sys.platform == 'linux' and os.geteuid() == 0 and socket.gethostname() == 'barge-vm'):
        raise unittest.SkipTest('kernel NFS mounts only in the throwaway guest (tools/vm)')


def sh(command, *args, check=True):
    """A shell line with $1... as given; its result, or a failure that shows what it said."""
    r = subprocess.run(['sh', '-c', command, 'sh', *map(str, args)], capture_output=True, text=True, timeout=120)
    if check and r.returncode: raise AssertionError(f'{command} {args}: exit {r.returncode}\n{r.stdout}{r.stderr}')
    return r

@contextmanager
def mounted(srv, path='/', options='vers=4.2'):
    """The mount point; a mount that cannot be unmounted cleanly fails the test."""
    at = Path(tempfile.mkdtemp(prefix='mnt-', dir='/run'))
    # soft: a server that died gives errors here instead of a test that never ends
    sh('mount -t nfs -o "$1,port=$2,soft,timeo=50,retrans=2" "127.0.0.1:$3" "$4"', options, srv.port, path, at)
    try:
        yield at
        sh('umount "$1"', at)
    finally:
        sh('umount -fl "$1" 2>/dev/null', at, check=False)
        at.rmdir()

def tree(top):
    """What cp -a must keep of a directory tree: names, types, modes, owners, times, link counts and contents."""
    out = {}
    for p in [top, *top.rglob('*')]:
        st = p.lstat()
        what = os.readlink(p) if p.is_symlink() else p.read_bytes() if p.is_file() else None
        out[str(p.relative_to(top))] = (st.st_mode, st.st_uid, st.st_gid, st.st_mtime_ns, st.st_nlink if p.is_file() else 0, what)
    return out


class Kernel(unittest.TestCase):
    maxDiff = None

    def test_single_tree(self):
        """MNT-01: no mountd and no rpcbind, a share at 4.2 and the whole tree at 4.1, over one port."""
        self.assertNotIn(':006F ', Path('/proc/net/tcp').read_text())  # nobody on port 111
        with Server(dirs=['Media/films', 'other']) as srv:
            (srv.export / 'Media/f').write_text('data')
            for path, version, names in ('/Media', '4.2', {'films', 'f'}), ('/', '4.1', {'Media', 'other'}):
                with self.subTest(path), mounted(srv, path, f'vers={version}') as at:
                    self.assertEqual(set(os.listdir(at)), names)
                    line = next(m for m in Path('/proc/mounts').read_text().splitlines() if str(at) in m)
                    self.assertIn(f'vers={version},', line)
                    sockets = {os.readlink(f) for f in Path(f'/proc/{srv.proc.pid}/fd').iterdir() if f.is_symlink()}
                    listening = [f[1] for f in map(str.split, Path('/proc/net/tcp').read_text().splitlines()) if f[3] == '0A' and f'socket:[{f[9]}]' in sockets]
                    self.assertEqual(listening, [f'00000000:{srv.port:04X}'])
            r = sh('mount -t nfs -o vers=4.2,port=$1 127.0.0.1:/absent /mnt', srv.port, check=False)
            self.assertIn('No such file or directory', r.stderr)
            self.assertNotEqual(r.returncode, 0)

    def test_exports_tree(self):
        """MNT-19: ext4, btrfs and an export nested in another, all below one mount of /."""
        with tempfile.TemporaryDirectory(dir='/btrfs') as b, tempfile.TemporaryDirectory(dir='/ext4') as e:
            for d in f'{b}/snap', f'{e}/Media/icloud': os.makedirs(d)
            Path(e, 'Media/film').write_text('film')
            Path(e, 'Media/icloud/photo').write_text('photo')
            with Server(exports=f'{b} *(rw)\n{e}/Media *(rw)\n{e}/Media/icloud *(ro)\n') as srv, mounted(srv) as at:
                btrfs, media = at / b[1:], at / e[1:] / 'Media'
                icloud = media / 'icloud'
                sh('ls -lR "$1"', at)
                self.assertEqual((icloud / 'photo').read_text(), 'photo')
                self.assertEqual(len({p.stat().st_dev for p in (at, btrfs, media, icloud)}), 4)
                for there, here in (btrfs, b), (media, e):
                    client, server = os.statvfs(there), os.statvfs(here)
                    self.assertLess(abs(client.f_blocks * client.f_frsize - server.f_blocks * server.f_frsize), 1 << 20)  # the client counts in MiB
                (media / 'new').write_text('new')
                (btrfs / 'new').write_text('new')
                self.assertEqual((Path(e, 'Media/new').read_text(), Path(b, 'new').read_text()), ('new', 'new'))
                self.assertIn('Read-only file system', sh('touch "$1/new"', icloud, check=False).stderr)

    def test_remove_while_listing(self):
        """DIR-03: rm -rf of 5,000 files while another mount lists them."""
        with Server(dirs=['big'], verbose=0) as srv:
            for i in range(5000): (srv.export / 'big' / f'file-{i}').touch()
            with mounted(srv, options='vers=4.2,nosharecache') as a, mounted(srv, options='vers=4.2,nosharecache,noac') as b:
                stop, errors, listings = threading.Event(), [], []
                def lister():
                    while not stop.is_set():
                        try: listings.append(len(os.listdir(b / 'big')))
                        except OSError as e:  # ENOENT or ESTALE, once the directory itself has gone; Linux drops its inode a little before its name
                            time.sleep(0.1)
                            if (srv.export / 'big').exists(): errors.append(e)
                            else: return
                t = threading.Thread(target=lister)
                t.start()
                try:
                    while not listings and t.is_alive(): stop.wait(0.01)
                    sh('rm -rf "$1/big"', a)
                finally:
                    stop.set()
                    t.join()
                self.assertEqual((errors, os.listdir(srv.export), listings[0]), ([], [], 5000))

    def test_attributes(self):
        """ATT-09: touch, truncate, chmod and cp -a through a 4.2 mount, compared with the source and the server's disk."""
        with Server() as srv, mounted(srv) as at, tempfile.TemporaryDirectory(dir='/ext4') as s:
            source, f = Path(s) / 'tree', srv.export / 'f'
            def on_disk(command):
                sh(command, at / 'f')
                return f.stat()
            before = on_disk('touch "$1"').st_mtime
            for year in 1969, 2040:
                with self.subTest('touch -d', year=year):
                    want = int(sh('date -ud "$1-06-01 00:00:07" +%s', year).stdout)
                    self.assertEqual(on_disk(f'touch -d "{year}-06-01 00:00:07 UTC" "$1"').st_mtime, want)
                    self.assertEqual((at / 'f').stat().st_mtime, want)
            self.assertGreaterEqual(on_disk('touch "$1"').st_mtime, before)
            self.assertEqual(on_disk('truncate -s 5000 "$1"').st_size, 5000)
            self.assertEqual(on_disk('truncate -s 7 "$1"; chmod 4751 "$1"').st_mode & 0o7777, 0o4751)
            (source / 'd/empty').mkdir(parents=True)
            (source / 'd/big').write_bytes(os.urandom(300000))
            os.link(source / 'd/big', source / 'big-too')
            (source / 'soft').symlink_to('d/big')
            for n, mode, owner in ('suid', 0o4755, 501), ('private', 0o600, 1002):
                (source / n).write_text(n)
                os.chown(source / n, owner, 20)
                os.chmod(source / n, mode)
            os.chmod(source / 'd', 0o2750)
            for i, p in enumerate([*source.rglob('*'), source]): os.utime(p, ns=(10**18 + i, -10**15 + i if i % 2 else 2**31 * 10**9 + i), follow_symlinks=False)
            sh('cp -a "$1" "$2"; sync', source, at)
            self.assertEqual(tree(srv.export / 'tree'), tree(source))
            used = [int(sh('du -s --apparent-size -B1 "$1"', p).stdout.split()[0]) for p in (at / 'tree', source)]
            self.assertLess(abs(used[0] - used[1]), 100000)  # the linked 300,000 bytes count once
            twice = {(at / 'tree' / n).stat().st_ino for n in ('d/big', 'big-too')}
            self.assertEqual(twice, {(srv.export / 'tree/big-too').stat().st_ino})


if __name__ == '__main__':
    unittest.main()
