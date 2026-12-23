"""Linux NFS clients at work on barge while things break, with a local ext4 directory as the oracle. Only in the guest:

    tools/vm/run.py DIR 'BARGE=/host/... TMPDIR=/ext4 python3 /host/.../tests/kernel/chaos.py [--seed N] [--seconds S] [--faults a,b] [--log F]'

One mount at 4.2 and one at 4.1, each through a proxy of its own. On each, processes with a directory of their own do random
operations on the mount and on the oracle, and compare every result; one process adds to a number under a lock that both
mounts share; one reads files that the server's own processes change. Meanwhile the faults come: barge killed and
restarted at once or after a while, stopped for a moment, connections reset, or cut for longer than a lease.
At the end the export, the oracle and a new mount must be the same, no process may hang, and the kernel log must be clean.
The seed fixes the operations and the order of the faults, not how they meet."""
import argparse, contextlib, errno, fcntl, itertools, json, mmap, multiprocessing, os, random, re, shutil, signal, socket, stat, struct, subprocess
import sys, tempfile, threading, time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[1] / 'wire'))
from nfs4 import Server  # noqa: E402

FAULTS = 'kill', 'down', 'pause', 'reset', 'cut'
fork = multiprocessing.get_context('fork')


class Proxy:
    """A port in front of barge: reset() ends its connections with a TCP reset, and nothing passes while open is clear."""
    def __init__(self, port):
        self.server, self.pairs, self.open, self.listener = port, [], threading.Event(), socket.create_server(('127.0.0.1', 0))
        self.port = self.listener.getsockname()[1]
        self.open.set()
        threading.Thread(target=self._accept, daemon=True).start()
    def close(self): self.listener.close(); self.open.set(); self.reset()
    def _accept(self):
        with contextlib.suppress(OSError):
            while True: threading.Thread(target=self._serve, args=[self.listener.accept()[0]], daemon=True).start()
    def _serve(self, client):
        for _ in range(1000):  # a client that is refused waits 3 s and more before it tries again: wait here for barge instead
            with contextlib.suppress(OSError): server = socket.create_connection(('127.0.0.1', self.server)); break
            time.sleep(0.01)
        else: return client.close()
        pair = client, server
        self.pairs.append(pair)
        threading.Thread(target=self._pump, args=pair[::-1], daemon=True).start()
        self._pump(*pair)
    def _pump(self, source, target):
        with contextlib.suppress(OSError):
            while data := source.recv(1 << 18):
                self.open.wait()
                target.sendall(data)
        for s in source, target:
            with contextlib.suppress(OSError): s.shutdown(socket.SHUT_RDWR)
    def reset(self):
        pairs, self.pairs = self.pairs, []
        for s in itertools.chain(*pairs):
            with contextlib.suppress(OSError):
                s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                s.shutdown(socket.SHUT_RD)  # wakes the thread that reads it, which would keep it open
            s.close()


class Gap(Exception): pass


class Files:
    """Random operations in one directory of the mount, each repeated in the oracle's; .kills counts barge's deaths."""
    def __init__(self, mount, oracle, rng, kills):
        self.sides, self.rng, self.kills, self.open, self.replays, self.slowest = (mount, oracle), rng, kills, [], 0, (0, '')
    def path(self, new=0.3):
        """A name, most of the time one that is there."""
        r, there = self.rng, [os.path.relpath(os.path.join(at, n), self.sides[1]) for at, ds, fs in os.walk(self.sides[1]) for n in ds + fs]
        if there and r.random() > new: return r.choice(sorted(there))
        dirs = ['', *sorted(p for p in there if p.count('/') < 2 and os.path.isdir(os.path.join(self.sides[1], p)) and not os.path.islink(os.path.join(self.sides[1], p)))]
        return os.path.join(r.choice(dirs), r.choice('abcdefgh'))
    def both(self, what, do, replayed=()):
        """do(directory, side) on both sides must give the same value or errno. barge's death loses its reply cache, so a request
        it had carried out may then fail with one of replayed when the client sends it again: that is NFS, not a gap."""
        before, results, began = self.kills.value, [], time.monotonic()
        for side, at in enumerate(self.sides):
            try: results.append(do(at, side))
            except OSError as e: results.append(e.errno)
            if side == 0 and results[0] == errno.ENOTEMPTY and any(n.startswith('.nfs') for _, _, names in os.walk(at) for n in names): return None  # removed while open
        got, expected = results
        self.slowest = max(self.slowest, (round(time.monotonic() - began, 2), what))
        if got == expected: return got
        if self.kills.value != before and got in replayed and not (isinstance(expected, int) and expected in errno.errorcode): self.replays += 1; return got
        def show(x): return errno.errorcode[x] if isinstance(x, int) and x in errno.errorcode else repr(x)[:200] if not isinstance(x, bytes) else f'{len(x)} bytes'
        if isinstance(got, bytes) and isinstance(expected, bytes):
            at = next((i for i, (a, b) in enumerate(zip(got, expected)) if a != b), min(len(got), len(expected)))
            raise Gap(f'{what}: {len(got)} bytes instead of {len(expected)}, first different at {at}: {got[at:at + 16]!r} instead of {expected[at:at + 16]!r}')
        raise Gap(f'{what}: {show(got)} instead of {show(expected)}')
    def data(self): return self.rng.randbytes(self.rng.choice([1, 100, 4096, 5000, 70000, 300000]))
    def offset(self): return self.rng.choice([0, 0, 1, 4095, 4096, 10000, 131072, 1 << 20])

    # by name
    def write(self):
        p, data, at, sync = self.path(), self.data(), self.offset(), self.rng.random() < .3
        flags = os.O_WRONLY | os.O_CREAT | self.rng.choice([0, 0, os.O_TRUNC, os.O_APPEND, os.O_EXCL])
        def do(top, _):
            fd = os.open(os.path.join(top, p), flags, 0o644)
            try:
                n = os.pwrite(fd, data, at)
                if sync: os.fsync(fd)
            finally: os.close(fd)
            return ('wrote', n)
        self.both(f'write {len(data)} at {at} of {p}, flags {flags:o}', do)
    def read(self):
        p = self.path(0)
        self.both(f'read {p}', lambda top, _: Path(top, p).read_bytes())
    def direct(self):
        p, data = self.path(), self.rng.randbytes(8192)
        def do(top, side):
            with mmap.mmap(-1, 8192) as page:
                page.write(data)
                fd = os.open(os.path.join(top, p), os.O_RDWR | os.O_CREAT | (0 if side else os.O_DIRECT), 0o644)
                try: return 'wrote', os.pwrite(fd, page, 4096)
                finally: os.close(fd)
        self.both(f'O_DIRECT write to {p}', do)
    def mapped(self):
        p, data = self.path(0), self.rng.randbytes(50)
        def do(top, _):
            with open(os.path.join(top, p), 'r+b') as f:
                if os.fstat(f.fileno()).st_size < 100: return 'small'
                with mmap.mmap(f.fileno(), 0) as m: m[50:100] = data; m.flush()
        self.both(f'mmap write to {p}', do)
    def truncate(self):
        p, size = self.path(0), self.offset()
        self.both(f'truncate {p} to {size}', lambda top, _: os.truncate(os.path.join(top, p), size))
    def copy(self):
        p, q, n = self.path(0), self.path(), self.offset()
        def do(top, _):
            with open(os.path.join(top, p), 'rb') as f, open(os.path.join(top, q), 'ab' if n else 'r+b') as g:
                if os.path.sameopenfile(f.fileno(), g.fileno()): return 'itself'
                g.seek(0) if not n else None
                done = 0
                while got := f.read(65536) if n else os.copy_file_range(f.fileno(), g.fileno(), 1 << 20): done += len(got) if n else got; n and g.write(got)
                return ('copied', done)
        self.both(f'copy {p} to {q}' + (' by read and write' if n else ''), do)
    def mkdir(self):
        p = self.path(1)
        self.both(f'mkdir {p}', lambda top, _: os.mkdir(os.path.join(top, p), 0o755), (errno.EEXIST,))
    def symlink(self):
        p = self.path(1)
        self.both(f'symlink {p}', lambda top, _: os.symlink('a/b', os.path.join(top, p)), (errno.EEXIST,))
    def link(self):
        p, q = self.path(0), self.path(.8)
        self.both(f'link {p} {q}', lambda top, _: os.link(os.path.join(top, p), os.path.join(top, q), follow_symlinks=False), (errno.EEXIST,))
    def rename(self):
        p, q = self.path(0), self.path(.6)
        self.both(f'rename {p} {q}', lambda top, _: os.rename(os.path.join(top, p), os.path.join(top, q)), (errno.ENOENT, errno.ENOTDIR))
    def unlink(self):
        p = self.path(0)
        self.both(f'unlink {p}', lambda top, _: os.unlink(os.path.join(top, p)), (errno.ENOENT,))
    def rmdir(self):
        p = self.path(0)
        self.both(f'rmdir {p}', lambda top, _: os.rmdir(os.path.join(top, p)), (errno.ENOENT,))
    def chmod(self):
        p, mode = self.path(0), self.rng.choice([0o600, 0o640, 0o755, 0o711])
        if os.path.isdir(os.path.join(self.sides[1], p)): mode |= 0o100  # HX-12
        self.both(f'chmod {mode:o} {p}', lambda top, _: os.chmod(os.path.join(top, p), mode))
    def utime(self):
        p, t = self.path(0), self.rng.randrange(10**18)
        def do(top, _):
            os.utime(os.path.join(top, p), ns=(t, t))
            return 'time', os.stat(os.path.join(top, p)).st_mtime_ns
        self.both(f'utime {p}', do)
    def stat(self):
        p = self.path()
        def do(top, _):
            st = os.lstat(os.path.join(top, p))
            return oct(st.st_mode), 0 if stat.S_ISDIR(st.st_mode) else st.st_size, st.st_uid  # a name removed while open still counts as a link
        self.both(f'stat {p}', do)
    def list(self):
        self.both('list', lambda top, _: sorted(os.path.relpath(os.path.join(at, n), top) for at, ds, fs in os.walk(top) for n in ds + fs if not n.startswith('.nfs')))

    # on files kept open, whatever happens to their names
    def keep(self):
        if len(self.open) > 4: return self.drop()
        p, fds = self.path(.5), [None, None]
        def do(top, side): fds[side] = os.open(os.path.join(top, p), os.O_RDWR | os.O_CREAT, 0o644)
        self.both(f'open {p}', do)
        if None not in fds: self.open.append((p, fds))
    def drop(self):
        if not self.open: return
        p, fds = self.open.pop(self.rng.randrange(len(self.open)))
        self.both(f'close {p}', lambda _, side: os.close(fds[side]))
    def use(self):
        if not self.open: return self.keep()
        (p, fds), data, at = self.rng.choice(self.open), self.data(), self.offset()
        def lock(fd):
            fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB, 10, at)
            os.pwrite(fd, data[:10], at)
            fcntl.lockf(fd, fcntl.LOCK_UN, 10, at)
        do = self.rng.choice([('read', lambda fd: os.pread(fd, 1 << 21, at)), ('write', lambda fd: ('wrote', os.pwrite(fd, data, at))), ('fsync', os.fsync),
                                    ('truncate', lambda fd: os.ftruncate(fd, at)), ('lock', lock), ('stat', lambda fd: ('size', os.fstat(fd).st_size))])
        self.both(f'{do[0]} at {at} of the open {p}', lambda _, side: do[1](fds[side]))

    def step(self):
        r = self.rng
        getattr(self, r.choice(['write'] * 5 + ['read'] * 4 + ['use'] * 6 + ['keep', 'keep', 'direct', 'mapped', 'truncate', 'copy', 'copy', 'mkdir', 'mkdir', 'symlink', 'link',
                                'rename', 'rename', 'rename', 'unlink', 'unlink', 'rmdir', 'chmod', 'utime', 'stat', 'stat', 'list']))()


def work(files, stop, say):
    """The process with a directory of its own."""
    n = 0
    while not stop.is_set(): files.step(); n += 1
    slowest = files.slowest
    while files.open: files.drop()
    for at, dirs, names in os.walk(files.sides[1], topdown=False):  # the same times on both sides, for the comparison
        for p in [os.path.join(at, x) for x in names] + [at]:
            if not os.path.islink(p):
                for top in files.sides: os.utime(os.path.normpath(os.path.join(top, os.path.relpath(p, files.sides[1]))), ns=(10**18, 10**18))
    say(operations=n, replays=files.replays, slowest=slowest)


def count(path, calm, stop, say):
    """Adds one under a lock again and again. A lock lost because the client was away for longer than a lease, by a cut or by
    its own growing pause between two connections, fails that one with EIO. Asks for the lock only when calm: see Chaos.fault."""
    sure = lost = 0
    while not stop.is_set():
        fd = os.open(path, os.O_RDWR)
        try:
            while True:  # F_SETLKW waits up to 30 s between its tries, as barge has no CB_NOTIFY_LOCK
                calm.wait()
                try: fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); break
                except BlockingIOError: time.sleep(0.01)
            n = int(os.pread(fd, 20, 0) or b'0')
            os.pwrite(fd, b'%d' % (n + 1), 0)
            os.fsync(fd)
            fcntl.lockf(fd, fcntl.LOCK_UN)
            sure += 1
        except OSError as e:
            if e.errno != errno.EIO: raise
            lost += 1
        finally:
            with contextlib.suppress(OSError): os.close(fd)
        time.sleep(0.005)
    say(sure=sure, lost=lost)


def watch(mount, export, rng, stop, say, limit):
    """Changes files on the server's disk as its other programs do, and waits for each change to show on the mount."""
    worst, n = (0, ''), 0
    def look():
        try: return seen.read_bytes()
        except FileNotFoundError: return None
    while not stop.is_set():
        name, how, data = rng.choice('xyz'), rng.choice(['rewrite', 'append', 'replace', 'remove']), rng.randbytes(rng.randrange(1, 9000))
        at, seen = export / name, mount / name
        look()  # so that the client has it, and often a delegation
        if how == 'replace': (export / 'new').write_bytes(data); os.rename(export / 'new', at)
        elif how == 'remove': at.unlink(missing_ok=True)
        else:
            with open(at, 'ab' if how == 'append' else 'wb') as f: f.write(data)
        want, since = at.read_bytes() if at.exists() else None, time.monotonic()
        while (got := look()) != want:
            if time.monotonic() - since > limit:
                raise Gap(f'{how} on the server, {limit} s later the client has {got if got is None else len(got)} bytes instead of {want if want is None else len(want)}')
            time.sleep(0.01)
        worst, n = max(worst, (round(time.monotonic() - since, 2), how)), n + 1
    say(changes=n, slowest=worst)


def tree(top, times=True):
    """What is under top, but for what the client made of files removed while open."""
    out = {}
    for at, dirs, names in os.walk(top):
        for n in ['.'] * (at == str(top)) + dirs + names:
            p = Path(at, n)
            st = p.lstat()
            kind = stat.S_IFMT(st.st_mode)
            out[str(p.relative_to(top))] = (oct(st.st_mode), st.st_uid, st.st_mtime_ns if times and kind != stat.S_IFLNK else 0, 0 if kind == stat.S_IFDIR else st.st_nlink,
                                            os.readlink(p) if kind == stat.S_IFLNK else p.read_bytes() if kind == stat.S_IFREG else None)
    return out


def differences(what, a, b):
    def brief(v): return v and (*v[:4], v[4] if not isinstance(v[4], bytes) else f'{len(v[4])} bytes')
    return [f'{what}: {p} is {brief(a.get(p))}, not {brief(b.get(p))}' + (' (same but for the bytes)' if a.get(p) and b.get(p) and a[p][:4] == b[p][:4] else '')
            for p in sorted(a.keys() | b.keys()) if a.get(p) != b.get(p)][:5]


class Chaos:
    def __init__(self, seed=1, seconds=20, faults=FAULTS, lease=3, workers=2, log=lambda _: None, keep=None):
        self.seed, self.seconds, self.faults, self.lease, self.workers, self.log = seed, seconds, faults, lease, workers, log
        self.keep = keep  # where to leave barge's log, with every operation in it
        self.gaps, self.notes = [], {}
    def mount(self, port, options, at):
        at.mkdir()
        subprocess.run(['mount', '-t', 'nfs4', '-o', f'{options},port={port},hard,timeo=100,nosharecache,actimeo=1', '127.0.0.1:/', at], check=True, timeout=20)
        return at
    def spawn(self, name, target, *args):
        out = self.dir / name
        def run():
            os.chdir('/')
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            self.go.wait()
            try: target(*args, self.stop, lambda **facts: out.write_text(json.dumps(facts)), *([30] if target is watch else []))
            except Gap as e: out.write_text(json.dumps({'gap': str(e)}))
            except OSError as e: out.write_text(json.dumps({'gap': repr(e)}))
            os._exit(0)
        p = fork.Process(target=run, name=name, daemon=True)
        p.start()
        return p
    def fault(self, how, srv, proxies, mounts, rng):
        """barge forgets a client that has been away for a lease once another wants a lock it holds, as nfsd does. The replies it
        would repeat go with it, and Linux drops what was written under the lock. So nobody asks for the lock that the two mounts
        share before a client whose connection broke is back; then it must have lost nothing."""
        if how in ('kill', 'down'):
            srv.kill()
            self.kills.value += 1  # before anything is sent again
            if how == 'down': time.sleep(rng.uniform(.2, 1))
            srv.start()
        elif how == 'pause': srv.pause(); time.sleep(rng.uniform(.1, 1)); srv.resume()
        else:
            self.calm.clear()
            p, m = rng.choice(list(zip(proxies, mounts)))
            if how == 'cut':
                p.open.clear()
                time.sleep(self.lease + rng.uniform(.2, 1))
            if how == 'reset' or rng.random() < .5: p.reset()
            p.open.set()
            subprocess.run(['stat', '-f', m], stdout=subprocess.DEVNULL, timeout=60)  # always asks the server
            self.calm.set()
    def join(self, processes, seconds):
        """Wait for all to end; whoever does not is hung."""
        end = time.monotonic() + seconds
        for p in processes:
            p.join(max(0.01, end - time.monotonic()))
            if p.is_alive():
                stack = Path(f'/proc/{p.pid}/stack').read_text().split('\n')[:6]
                self.gaps.append(f'{p.name} hangs: ' + ' < '.join(re.sub(r'^\[<0>\] |\+0x.*', '', x) for x in stack if x))
                p.kill()
                p.join(5)
    def run(self):
        rng, mounts, proxies = random.Random(self.seed), [], []
        self.kills, self.go, self.stop, self.dir = fork.Value('i', 0), fork.Event(), fork.Event(), Path(tempfile.mkdtemp(prefix='chaos-'))
        self.calm = fork.Event()
        self.calm.set()
        subprocess.run(['dmesg', '-C'])
        oracle, done = self.dir / 'oracle', {}
        with Server(lease=self.lease, verbose=int(bool(self.keep))) as srv:
            try:
                (srv.export / 'nas').mkdir()
                (srv.export / 'number').write_bytes(b'0')
                processes = []
                for options in 'vers=4.2', 'vers=4.1':
                    m = self.dir / options
                    for i in range(self.workers):
                        mine = f'{options[5:]}-{i}'
                        (srv.export / mine).mkdir()
                        (oracle / mine).mkdir(parents=True)
                        processes.append(self.spawn(f'files {mine}', work, Files(str(m / mine), str(oracle / mine), random.Random(f'{self.seed}/{mine}'), self.kills)))
                    (srv.export / 'nas' / options[5:]).mkdir()
                    processes += [self.spawn(f'count {options[5:]}', count, m / 'number', self.calm),
                                  self.spawn(f'watch {options[5:]}', watch, m / 'nas' / options[5:], srv.export / 'nas' / options[5:], random.Random(f'{self.seed}/{options}'))]
                for options in 'vers=4.2', 'vers=4.1':  # only now: a process forked later would hold the proxy's connections open
                    proxies.append(Proxy(srv.port))
                    mounts.append(self.mount(proxies[-1].port, options, self.dir / options))
                self.go.set()
                end = time.monotonic() + self.seconds
                while time.monotonic() < end and all(p.is_alive() for p in processes):
                    time.sleep(rng.uniform(.3, 1.5))
                    if not self.faults: continue
                    how = rng.choice(self.faults)
                    done[how] = done.get(how, 0) + 1
                    self.log(how)
                    if srv.proc.poll() is not None: self.gaps.append(f'barge died: {srv.log[-1500:]}'); break
                    self.fault(how, srv, proxies, mounts, rng)
                self.stop.set()
                self.join(processes, 30)
                for p in processes:
                    said = self.dir / p.name
                    facts = json.loads(said.read_text()) if said.exists() else {'gap': 'ended without a word'}
                    if 'gap' in facts: self.gaps.append(f'{p.name}: {facts["gap"]}')
                    self.notes[p.name] = facts
                self.finish(srv, mounts, oracle)
            finally:
                self.stop.set()
                self.go.set()
                self.calm.set()
                for p in proxies: p.open.set()
                for m in mounts:
                    if subprocess.run(['umount', m], capture_output=True, timeout=30).returncode: subprocess.run(['umount', '-fl', m], capture_output=True)
                for p in proxies: p.close()
                if self.keep: shutil.copy(srv.state / 'log', self.keep)
                shutil.rmtree(self.dir, ignore_errors=True)
        # the client also says "lost 1 locks" for a LOCK that was refused or under way: count() finds the locks that are really lost
        quiet = 'Regist|not responding, still trying|server 127.0.0.1 OK|lost [0-9]+ locks'
        bad = [x for x in subprocess.run(['dmesg'], capture_output=True, text=True).stdout.splitlines() if re.search(r'NFS|nfs|RPC|lockd|BUG|WARN|hung|blocked for|Oops', x) and not re.search(quiet, x)]
        if bad: self.gaps.append('kernel log: ' + ' | '.join(bad[:5]))
        self.notes['faults'] = done
        return self.gaps
    def finish(self, srv, mounts, oracle):
        """Unmount, and compare the server's disk, the oracle and what a new client sees."""
        for m in list(mounts):
            r = subprocess.run(['umount', m], capture_output=True, text=True, timeout=30)
            if r.returncode: self.gaps.append(f'umount: {r.stderr.strip()}')
            else: mounts.remove(m)
        hung = {g.split(': ')[0] for g in self.gaps}
        fresh = self.mount(srv.port, 'vers=4.2', self.dir / 'fresh')
        mounts.append(fresh)
        for d in sorted(oracle.iterdir()):
            if any(d.name in h for h in hung): continue  # the two sides parted when it stopped
            want, disk = tree(oracle / d.name), tree(srv.export / d.name)
            self.gaps += differences('on the server', disk, want) + differences('on a new mount', tree(fresh / d.name), disk)
        facts = [self.notes.get(f'count {v}', {}) for v in ('4.2', '4.1')]
        if all('sure' in f for f in facts):
            n, sure, lost = int((srv.export / 'number').read_bytes()), sum(f['sure'] for f in facts), sum(f['lost'] for f in facts)
            if not sure <= n <= sure + lost: self.gaps.append(f'the number is {n} after {sure} additions under the lock, and {lost} that failed')


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--seed', type=int, default=1)
    p.add_argument('--seconds', type=float, default=20)
    p.add_argument('--faults', default=','.join(FAULTS), help='some of the default, or none')
    p.add_argument('--log', help="write barge's log there, with every operation")
    a = p.parse_args()
    c = Chaos(a.seed, a.seconds, [f for f in a.faults.split(',') if f in FAULTS], keep=a.log, log=lambda s: print(s, end=' ', flush=True))
    gaps = c.run()
    print('', *(f'{k}: {v}' for k, v in c.notes.items()), *(f'GAP {g}' for g in gaps), sep='\n')
    sys.exit(bool(gaps))


if __name__ == '__main__': main()
