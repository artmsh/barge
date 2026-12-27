"""The service scripts, the checks and the install, with stub tools: SV and DL in docs/qa/scenarios.md. Nothing here reaches a network."""
import concurrent.futures, contextlib, hashlib, io, itertools, json, os, re, shutil, subprocess, sys, tempfile, time, unittest
from pathlib import Path
from unittest import mock
import deploy

REPO = Path(__file__).resolve().parents[2]
ELF = b'\x7fELF\x01' + bytes(13) + b'\x28' + bytes(45)  # a 32-bit ARM one, as far as promote.sh looks


class Scratch(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.log = self.tmp / 'log'
        self.env = {'PATH': str(self.tmp / 'bin'), 'HOME': str(self.tmp), 'LOG': str(self.log), 'T': str(self.tmp)}
        (self.tmp / 'bin').mkdir()

    def tools(self, *names, **stubs):
        """Fill PATH: the real tools of these names, and stubs, each an sh body run after it logged how it was called."""
        for n in names:
            real = shutil.which(n) or self.fail(f'no {n} on this machine')
            (self.tmp / 'bin' / n).symlink_to(real)
        for n, body in stubs.items():
            path = self.tmp / 'bin' / n.replace('_', '-')
            path.write_text(f'#!/bin/sh\nme="$H""{path.name} $*"\necho "$me" >>"$LOG"\n{body}\n')
            path.chmod(0o755)

    def run_in(self, *command, cwd=None, **env):
        return subprocess.run(command, cwd=cwd or self.tmp, env=self.env | {k: str(v) for k, v in env.items()}, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)

    def calls(self):
        """What the stubs logged since the last call."""
        lines = self.log.read_text().splitlines() if self.log.exists() else []
        self.log.write_text('')
        return lines


class StubGate(Scratch):
    """check.sh and gate.sh with stub tools. Each says "ran" and how it was called, and fails when that is $RED; what runs tests ends with $COUNT."""
    def setUp(self):
        super().setUp()
        self.repo = self.tmp / 'repo'
        for f in 'check.sh', 'gate.sh', 'cache.sh', 'artifact.py':
            (self.repo / 'tools/ci').mkdir(parents=True, exist_ok=True)
            shutil.copy(REPO / 'tools/ci' / f, self.repo / 'tools/ci')
        (self.repo / 'tools/z.sh').write_text('#!/bin/zsh\n')
        tests = 'echo "run.py: ran $me"; [ "$me" != "$RED" ] || exit 1; echo "${COUNT-3 passed; 1 skipped; 0 failed.}"; exit "${CODE:-0}"'
        self.tools('sh', 'git', 'grep', 'head', 'tail', 'date', 'xargs', 'dirname', 'cat', 'mkdir', 'mktemp', 'rm', 'cp', 'cut', 'touch', 'env',
                   zig='[ "$1" != version ] || { echo "${ZIG:-0.17.1}"; exit; }\necho "ran $me"; [ "$me" != "$RED" ] || exit 1\n'
                       'case $* in *"--prefix nas"*) mkdir -p nas/bin; echo binary >nas/bin/barge ;; *test-build*) mkdir -p "$4/bin"; cp "$T/bin/test" "$4/bin" ;; esac\n'
                       'echo "$ZIG_LOCAL_CACHE_DIR" >>"$T/caches"',
                   python3=f'case $1 in *artifact.py) exec "{sys.executable}" "$@" ;; esac; {tests}', test=tests, du='printf "%s\t%s\n" "${MB:-1}" "$2"',
                   **dict.fromkeys(('uvx', 'openspec', 'zsh'), 'echo "ran $me"; [ "$me" != "$RED" ]'), **{'run.py': tests})
        (self.repo / 'tools/vm').mkdir()
        shutil.move(self.tmp / 'bin/run.py', self.repo / 'tools/vm/run.py')
        self.env |= {'GIT_CONFIG_GLOBAL': '/dev/null', **{f'GIT_{who}_{what}': 't@t' for who in ('AUTHOR', 'COMMITTER') for what in ('NAME', 'EMAIL')}}
        for command in ['init', '-q'], ['add', '-A'], ['commit', '-qm', 'all']: self.assertEqual(self.run_in('git', *command, cwd=self.repo).returncode, 0)

    def check(self, **env):
        """check.sh in a copy of the repository: its exit code, what it printed, and the copy."""
        repo = Path(tempfile.mkdtemp(dir=self.tmp)) / 'repo'
        shutil.copytree(self.repo, repo)
        r = self.run_in('sh', 'tools/ci/check.sh', cwd=repo, **env)
        return r.returncode, r.stdout, repo

    def steps(self, output):
        """The commands of each step."""
        return {part.split('\n')[0]: re.findall('^(?:run.py: )?ran (.*)', part, re.M) for part in re.split('^== ', output.split('gate: passed')[0], flags=re.M)[1:]}


@unittest.skipUnless(shutil.which('git'), 'needs git')
class Checks(StubGate):
    def test_every_check_gates_the_build(self):
        """DL-01, DL-14: whichever command of the gate fails, its step is FAILED, the others still run, and nothing is built for the NAS."""
        code, green, repo = self.check()
        self.assertEqual((code, (repo / 'nas/bin/barge').exists(), re.findall('^FAILED.*', green, re.M)), (0, True, []), green)
        steps = self.steps(green)
        self.assertLessEqual({'zig 0.17.1', 'zig fmt', 'ruff', 'shellcheck', 'tools/ci tests', 'kernel aarch64-linux',
                              *(f'{kind} {on}' for kind in ('unit', 'wire') for on in ('mac', 'aarch64-linux', 'arm-linux'))}, set(steps))
        self.assertEqual([s for s, commands in steps.items() if not commands], ['zig 0.17.1'])
        rows = [('zig 0.17.1', {'ZIG': '0.17.0'}), *((step, {'RED': c}) for step, commands in steps.items() for c in commands)]
        with concurrent.futures.ThreadPoolExecutor(8) as pool: results = list(pool.map(lambda row: self.check(**row[1]), rows))
        for (step, how), (code, out, repo) in zip(rows, results, strict=True):
            with self.subTest(step=step, **how):
                self.assertEqual((code != 0, (repo / 'nas').exists()), (True, False))
                self.assertEqual(re.findall(r'^FAILED (.*) \(', out, re.M), [step, 'unit mac'] if step == 'build mac' else [step])  # which it has built
                self.assertEqual(re.findall('^== (.*)', out, re.M), list(steps))

    def test_provenance(self):
        """DL-04: barge.json names the commit, the file and how it was built, which is how check.sh builds it."""
        code, out, repo = self.check()
        self.assertEqual(code, 0, out)
        binary, about = repo / 'nas/bin/barge', json.loads((repo / 'nas/bin/barge.json').read_text())
        head = self.run_in('git', 'rev-parse', 'HEAD', cwd=self.repo).stdout.strip()
        self.assertEqual(about, dict(sha=head, sha256=hashlib.sha256(binary.read_bytes()).hexdigest(), zig='0.17.1', target='arm-linux-musleabi', cpu='generic+v7a'))
        build = next(c for c in self.calls() if '--prefix nas' in c)
        for flag in '-Doptimize=ReleaseSafe', f'-Dtarget={about["target"]}', f'-Dcpu={about["cpu"]}': self.assertIn(flag, build.split())
        deploy.verify(binary, about, head)

    def test_the_nas_build_is_32_bit_arm(self):
        """DL-04: the build for the NAS is an ELF that promote.sh takes."""
        binary = REPO / 'zig-out/gate/arm/bin/barge'
        if not binary.exists(): self.skipTest('tools/ci/gate.sh builds it first')
        with open(binary, 'rb') as f: head = f.read(20)
        self.assertEqual((head[:4], head[4], head[18]), (b'\x7fELF', 1, 40))

    def test_the_installer_is_tested_with_linux_tools(self):
        """DL-03: the gate runs these tests in the Linux guest too, where promote.sh finds flock and sha256sum."""
        gate = (REPO / 'tools/ci/gate.sh').read_text()
        self.assertRegex(gate, r"(?m)^  step '[^']+' tested guest \. \"[^\"]*python3 tests/run\.py tools/ci\"$")


@unittest.skipUnless(shutil.which('lockf'), 'hooks/gate needs lockf (macOS)')
class MainMoves(Scratch):
    def setUp(self):
        super().setUp()
        self.repo, self.state, self.hold = self.tmp / 'repo', self.tmp / 'state', self.tmp / 'hold'
        self.env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')} | self.env | {
            'PATH': os.environ['PATH'], 'LOCAL_CI_STATE': str(self.state), 'LOCAL_CI_QUIET': '1', 'GIT_CONFIG_GLOBAL': '/dev/null',
            **{f'GIT_{who}_{what}': 't@t' for who in ('AUTHOR', 'COMMITTER') for what in ('NAME', 'EMAIL')}}
        self.git('init', '-qb', 'main', self.repo, cwd=self.tmp)
        shutil.copytree(REPO / 'hooks', self.repo / 'hooks')
        (self.repo / 'hooks/ci.conf').write_text(f"NAME=hook-test\nGATE=true\nCMD='echo $REV >>{self.tmp}/runs; while [ -e {self.hold} ]; do sleep 0.02; done'\n"
                                                 f"DEPLOY='PATH={self.tmp}/bin:$PATH tools/ci/install.sh'\n")
        self.tools(secretspec='while [ "$1" != --sha ]; do shift; done; echo "$2" >>"$T/deployed"')
        (self.repo / 'tools/ci').mkdir(parents=True)
        shutil.copy(REPO / 'tools/ci/install.sh', self.repo / 'tools/ci')  # without a deploy.py to run
        self.commit('base')
        self.git('config', 'core.hooksPath', 'hooks')
        self.addCleanup(self.idle)

    def git(self, *args, cwd=None):
        r = self.run_in('git', *args, cwd=cwd or self.repo)
        self.assertEqual(r.returncode, 0, r.stdout)
        return r.stdout.strip()

    def commit(self, name):
        (self.repo / name).write_text(name)
        self.git('add', '-A')
        self.git('commit', '-qm', name)
        return self.git('rev-parse', 'HEAD')

    def lines(self, name): return (self.tmp / name).read_text().split() if (self.tmp / name).exists() else []

    def wait(self, true):
        end = time.monotonic() + 20
        while not true():
            if time.monotonic() > end: self.fail('nothing happened: ' + ((self.state / 'hook.log').read_text() if (self.state / 'hook.log').exists() else ''))
            time.sleep(0.02)

    def idle(self):
        self.hold.unlink(missing_ok=True)
        self.wait(lambda: not (self.state / 'lock').exists() and not (self.state / 'again').exists())

    def ran(self):
        """Wait until the newest main was run, and return the commits that were."""
        head = self.git('rev-parse', 'main')
        self.wait(lambda: (self.state / 'done').exists() and (self.state / 'done').read_text().strip() == head)
        self.idle()
        return self.lines('runs')

    def test_each_move_of_main_runs_once(self):
        """DL-02: commit, merge, rebase and reset of main run the checks on what main became; a branch does not."""
        expected = [first := self.commit('one')]
        self.assertEqual(self.ran(), expected)
        for name, *commands in (('merge', ['merge', '-q', '--no-ff', '--no-edit', 'side']), ('rebase', ['rebase', '-q', 'side']), ('reset', ['reset', '-q', '--hard', first])):
            with self.subTest(name):
                self.git('checkout', '-qB', 'side', first)
                self.commit(f'side-{name}')
                self.git('checkout', '-q', 'main')
                for c in commands: self.git(*c)
                expected.append(self.git('rev-parse', 'main'))
                self.assertEqual(self.ran(), expected)

    def move_during_a_run(self):
        self.hold.touch()
        old = self.commit('old')
        self.wait(lambda: self.lines('runs') == [old])
        self.commit('between')
        new = self.commit('new')
        self.wait(lambda: 'queued' in (self.state / 'hook.log').read_text())
        self.hold.unlink()
        return old, new, self.ran()

    def test_a_move_during_a_run_runs_again(self):
        """DL-02: main moved twice while the checks ran: one more run, of the newest."""
        old, new, ran = self.move_during_a_run()
        self.assertEqual(ran, [old, new])

    def test_main_is_pinned_only_during_publication(self):
        old = self.git('rev-parse', 'main')
        new = self.commit('new')
        self.ran()
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            with deploy._main_guard(self.repo / '.git', old): self.fail('published an old commit')
        self.assertEqual(caught.exception.returncode, 4)
        with deploy._main_guard(self.repo / '.git', new):
            self.assertNotEqual(self.run_in('git', 'update-ref', 'refs/heads/main', old, cwd=self.repo).returncode, 0)
        self.git('update-ref', 'refs/heads/main', old)
        self.ran()

    def test_a_commit_main_left_is_not_installed(self):
        """DL-08: the install runs only while the commit is still main's head, and the hook does not call the other one deployed."""
        old, new, _ = self.move_during_a_run()
        self.assertEqual(self.lines('deployed'), [new])
        said = (self.state / 'hook.log').read_text()
        self.assertEqual(re.findall(r'(\w+): passed and deployed', said)[-1:], [new[:7]])
        self.assertNotIn(f'{old[:7]}: passed and deployed', said)
        self.assertEqual((self.state / 'sequence').read_text(), '39\n')  # one install, one sequence


class Install(Scratch):
    """promote.sh in a root of its own. Where the NAS's tools are missing (the Mac) stubs do the same with others."""
    def setUp(self):
        super().setUp()
        mv = f'{shutil.which("mv")} -fh' if sys.platform == 'darwin' else f'{shutil.which("mv")} -fT'
        count = 'if [ -n "$COUNT" ]; then n=$(($(cat "$COUNT") + 1)); echo $n >"$COUNT"; [ $n != "$DIE" ] || { kill -9 $PPID; exit 1; }; fi\necho $PPID >>"$ROOT/order"\n'
        self.tools('sh', 'cat', 'cmp', 'cp', 'chmod', 'mkdir', 'od', 'readlink', 'rm', 'tr', 'sha256sum', *['flock'] * bool(shutil.which('flock')),
                   mv=count + f'if [ "$1" = -fT ]; then shift; exec {mv} "$@"; fi; exec {shutil.which("mv")} "$@"',
                   ln=count + f'exec {shutil.which("ln")} "$@"', sync=count,
                   **dict.fromkeys(('rc_service', 'rc_update', 'pkill', 'killall', 'openrc'), ''))
        if not shutil.which('flock'):
            flock = self.tmp / 'bin/flock'
            flock.write_text('#!/usr/bin/perl\nuse Fcntl ":flock"; open(my $f, ">&=", $ARGV[1]) or die; flock($f, LOCK_EX) or die;\n')
            flock.chmod(0o755)

    def root(self, name, old=b'#!/bin/sh\nread _\n'):
        """A NAS before its first install by CI."""
        root = self.tmp / name
        for d in 'usr/local/bin', 'etc/init.d', 'run': (root / d).mkdir(parents=True)
        (root / 'usr/local/bin/barge').write_bytes(old)
        (root / 'usr/local/bin/barge').chmod(0o755)
        (root / 'etc/init.d/barge').write_bytes(old)
        return root

    def stage(self, root, n):
        stage = Path(tempfile.mkdtemp(prefix='.barge-stage.', dir=root / 'usr/local/bin'))
        for f, data in ('barge', ELF + b'%d' % n), ('barge.json', b'%d' % n), ('barge.initd', b'%d' % n), ('barge.confd', b'default'): (stage / f).write_bytes(data)
        return [str(stage), str(n), f'{n:040x}', hashlib.sha256(ELF + b'%d' % n).hexdigest()]

    def promote(self, root, n, **env):
        return self.run_in('sh', str(REPO / 'nas/openrc/promote.sh'), *self.stage(root, n), BARGE_INSTALL_ROOT=root, ROOT=root, **env)

    def installed(self, root):
        """Which release the binary, its provenance and the init script are from."""
        def tag(path): return path.read_bytes().removeprefix(ELF)
        found = {tag(root / 'usr/local/bin/barge'), tag(root / 'etc/init.d/barge')}
        about = root / 'usr/local/bin/barge.json'
        if about.exists() and tag(about) != b'{}\n': found.add(tag(about))
        elif found == {b'1'} or found == {b'2'}: found.add(b'no provenance')
        return found

    def test_killed_anywhere(self):
        """DL-06, DL-04: killed before any mv, ln or sync, an install leaves one whole release live, and running it again finishes it."""
        def killed(first, die):
            root = self.root(f'{first}-{die}')
            if first == 2: self.assertEqual(self.promote(root, 1).returncode, 0)
            before, count = self.installed(root), root / 'count'
            count.write_text('0\n')
            code = self.promote(root, first, COUNT=count, DIE=die).returncode
            left = self.installed(root)
            again = self.promote(root, first)
            base = root / 'usr/local/lib/barge'
            return dict(ended=code == 0, whole=left in (before, {b'%d' % first}), again=again.returncode, now=self.installed(root),
                        sequence=(base / 'sequence').read_text().strip(), previous=tuple(sorted({(base / 'previous/sequence').read_text().strip()})))
        for first in 1, 2:
            with concurrent.futures.ThreadPoolExecutor(8) as pool: results = list(pool.map(killed, itertools.repeat(first, 32), range(1, 33)))
            self.assertEqual([r['ended'] for r in results], sorted(r['ended'] for r in results))
            self.assertGreater(sum(not r['ended'] for r in results), 15)
            self.assertTrue(results[-1]['ended'])
            for die, r in enumerate(results, 1):
                with self.subTest(install=first, killed_before=die):
                    self.assertEqual({k: v for k, v in r.items() if k != 'ended'},
                                     dict(whole=True, again=0, now={b'%d' % first}, sequence=str(first), previous=(str(first - 1),)))

    def test_two_at_once(self):
        """DL-07: of two installs at once the later sequence ends up live, and they do not run at the same time."""
        root = self.root('nas')
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            for n in range(1, 20, 2):
                (root / 'order').write_text('')
                done = list(pool.map(lambda k: self.promote(root, k), (n, n + 1) if n % 4 == 1 else (n + 1, n)))
                codes = dict(zip((n, n + 1) if n % 4 == 1 else (n + 1, n), (r.returncode for r in done)))
                self.assertEqual((codes[n + 1], codes[n] in (0, 3)), (0, True), done)  # 3: the later one was first
                self.assertEqual((self.installed(root), (root / 'usr/local/lib/barge/sequence').read_text()), ({b'%d' % (n + 1)}, f'{n + 1}\n'))
                turns = [pid for pid, _ in itertools.groupby((root / 'order').read_text().split())]
                self.assertEqual(len(turns), len(set(turns)), 'the two were at work at the same time')

    def test_prune_preserves_running_and_rollback(self):
        root = self.root('nas')
        base = root / 'usr/local/lib/barge'
        releases = base / 'releases'
        self.assertEqual(self.promote(root, 1).returncode, 0)
        running = (base / 'current').resolve()
        (root / 'run/barge.pid').write_text('123')
        proc = root / 'proc/123'
        proc.mkdir(parents=True)
        (proc / 'exe').symlink_to(running / 'barge')
        (releases / 'other').mkdir()
        for n in range(2, 6): self.assertEqual(self.promote(root, n).returncode, 0)
        kept = {(base / name).resolve() for name in ('current', 'previous')}
        self.assertEqual({p.name.split('-')[0] for p in kept}, {'4', '5'})
        self.assertEqual(set(releases.resolve().iterdir()), kept | {running, (releases / 'other').resolve()})
        (root / 'run/barge.pid').unlink()
        self.assertEqual(self.promote(root, 5).returncode, 0)
        self.assertTrue(running.exists())  # manually started
        (root / 'run/barge.pid').write_text('123')
        (proc / 'exe').unlink()
        self.assertEqual(self.promote(root, 5).returncode, 0)
        self.assertTrue(running.exists())  # process identity unknown
        (proc / 'exe').symlink_to((base / 'current/barge').resolve())
        self.assertEqual(self.promote(root, 5).returncode, 0)
        self.assertEqual(set(releases.resolve().iterdir()), kept | {(releases / 'other').resolve()})

    def test_the_service_goes_on(self):
        """DL-12: an install touches no service, and the running barge keeps its old file."""
        root = self.root('nas')
        running = subprocess.Popen([root / 'usr/local/bin/barge'], stdin=subprocess.PIPE)
        self.addCleanup(running.communicate)
        (root / 'run/barge.pid').write_text(f'{running.pid}\n')
        with open(root / 'usr/local/bin/barge', 'rb') as old:
            for n in 1, 2: self.assertEqual(self.promote(root, n).returncode, 0)
            self.assertEqual((running.poll(), old.read()), (None, b'#!/bin/sh\nread _\n'))
        self.assertEqual([c for c in self.calls() if c.split()[0] not in ('mv', 'ln', 'sync')], [])
        self.assertNotRegex((REPO / 'nas/openrc/promote.sh').read_text(), r'\bkill|rc-|pidof|/etc/init\.d/barge (re)?start')

    def nas(self, root):
        """ssh and scp stubs that act on this root; ssh fails as a lost connection while the file "drop" is there, or once
        after a command that has the words of the file "drop-after" in it."""
        self.tools('ls', 'dirname', 'mktemp', ssh=r'''
while [ $# -gt 0 ]; do case $1 in -o|-i) shift 2 ;; *) break ;; esac; done
shift
[ ! -e "$T/drop" ] || { echo "Connection refused" >&2; exit 255; }
case $1 in
  true) ;;
  mktemp*) d=$(mktemp -d "$ROOT/usr/local/bin/.barge-stage.XXXXXX"); echo "/usr/local/bin/${d##*/}" ;;
  "rm -rf -- "*) rm -rf "$ROOT${1#rm -rf -- }" ;;
  sh) shift 3; stage=$1; shift; BARGE_INSTALL_ROOT=$ROOT sh -s -- "$ROOT$stage" "$@" || exit ;;
  *) echo "unexpected: $*" >&2; exit 99 ;;
esac
[ ! -e "$T/drop-after" ] || case $me in *"$(cat "$T/drop-after")"*) rm "$T/drop-after"; exit 255 ;; esac''',
                   scp='while [ $# -gt 2 ]; do shift; done; cp "$1" "$ROOT${2#*:}"', secretspec='while [ "$1" != -- ]; do shift; done; shift; exec "$@"')
        self.env |= {'ROOT': str(root)}

    def artifact(self, at, n):
        """What check.sh leaves for commit n."""
        at.write_bytes(ELF + b'%d' % n)
        at.with_suffix('.json').write_text(json.dumps(dict(sha=f'{n:040x}', sha256=hashlib.sha256(at.read_bytes()).hexdigest(), zig='0.17.1',
                                                           target='arm-linux-musleabi', cpu='generic+v7a')))
        return at

    def deploy(self, n):
        """deploy.py for release n: (what it printed, the delays it waited, the error it ended with)."""
        binary = self.artifact(self.tmp / 'barge', n)
        out, slept, error = io.StringIO(), [], None
        with mock.patch.dict(os.environ, self.env, clear=True), contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            try: deploy.deploy('nas-root', binary, f'{n:040x}', n, sleep=slept.append)
            except subprocess.CalledProcessError as e: error = e
        return out.getvalue(), slept, error

    def test_retries(self):
        """DL-09: a refused connection is tried again after 5, 10, 20, 40 and 80 s, each with a 10 s connect timeout, then fails."""
        self.nas(self.root('nas'))
        (self.tmp / 'drop').touch()
        _, slept, error = self.deploy(1)
        self.assertEqual((slept, error.returncode), ([5, 10, 20, 40, 80], 255))
        self.assertEqual([('ConnectTimeout=10' in c, c.endswith('nas-root true')) for c in self.calls()], [(True, True)] * 6)

    def test_connection_lost_after_publishing(self):
        """DL-10: the install went through and only its answer was lost: the retry says so and succeeds."""
        root = self.root('nas')
        self.nas(root)
        (self.tmp / 'drop-after').write_text('sh -s --')
        out, slept, error = self.deploy(1)
        self.assertEqual((slept, error), ([5], None))
        self.assertIn('Already installed', out)
        self.assertEqual((root / 'usr/local/lib/barge/sequence').read_text(), '1\n')
        self.assertEqual((root / 'usr/local/bin/barge').read_bytes(), ELF + b'1')
        self.assertEqual(list((root / 'usr/local/bin').glob('.barge-stage*')), [])
        self.assertNotIn('rc-', ' '.join(self.calls()))  # and no service was touched (DL-12)

    def test_a_sequence_behind_is_no_success(self):
        """DL-10: install.sh whose sequence fell behind the NAS's (a manual install, a lost file) installs nothing, and says so."""
        root, repo, state = self.root('nas'), self.tmp / 'repo', self.tmp / 'state'
        self.nas(root)
        self.tools(git='case "$*" in *update-ref*) read -r a; read -r b; read -r c; echo "start: ok"; echo "prepare: ok"; read -r d; echo "abort: ok";; *) echo "$REV";; esac')  # main is where the commit is
        self.assertEqual(self.promote(root, 60).returncode, 0)
        shutil.copytree(REPO / 'nas/openrc', repo / 'nas/openrc')
        (repo / 'tools/ci').mkdir(parents=True)
        for f in 'install.sh', 'deploy.py': shutil.copy(REPO / 'tools/ci' / f, repo / 'tools/ci')
        (repo / 'nas/bin').mkdir()
        self.artifact(repo / 'nas/bin/barge', 7)
        (self.tmp / 'bin/python3').symlink_to(sys.executable)
        r = self.run_in('sh', str(repo / 'tools/ci/install.sh'), REV=f'{7:040x}', LOCAL_CI_STATE=state)
        self.assertEqual(self.installed(root), {b'60'})
        self.assertIn('not installed', r.stdout)
        self.assertNotIn('Traceback', r.stdout)
        self.assertEqual((r.returncode, (state / 'sequence').exists()), (3, False), 'the hook reports "passed and deployed"')
        (state / 'sequence').write_text('60\n')  # as install.sh says
        self.artifact(repo / 'nas/bin/barge', 61)
        r = self.run_in('sh', str(repo / 'tools/ci/install.sh'), REV=f'{61:040x}', LOCAL_CI_STATE=state)
        self.assertEqual((r.returncode, (root / 'usr/local/bin/barge').read_bytes(), (state / 'sequence').read_text()), (0, ELF + b'61', '61\n'), r.stdout)


class ServiceScripts(Scratch):
    def test_init_script(self):
        """SV-01: through the release's symlink /etc/conf.d/barge applies, not the one beside the release; depend and start_pre."""
        etc, release = self.tmp / 'etc', self.tmp / 'lib/releases/1'
        for d in etc / 'conf.d', etc / 'init.d', release, release.parent / 'conf.d', self.tmp / 'export': d.mkdir(parents=True)
        text = (REPO / 'nas/openrc/barge.initd').read_text()
        self.assertIn('BARGE_CONF:-/etc/conf.d/barge}', text)
        (release / 'barge.initd').write_text(text.replace('BARGE_CONF:-/etc/conf.d/barge}', f'BARGE_CONF:-{etc}/conf.d/barge}}'))
        (etc / 'init.d/barge').symlink_to(release / 'barge.initd')
        (release.parent / 'conf.d/barge').write_text('BARGE_LEASE=1\n')
        (release / 'barge.confd').write_text('BARGE_LEASE=2\n')
        self.tools('sh')
        openrc = 'need() { echo "need $*"; }; checkpath() { echo "checkpath $*"; }; eerror() { echo "eerror $*"; }; '
        def run(then, **conf):
            (etc / 'conf.d/barge').write_text(''.join(f'{k}={v}\n' for k, v in ({'BARGE_LEASE': 33, 'BARGE_DIR': self.tmp / 'export'} | conf).items()))
            return self.run_in('sh', '-c', f'{openrc}. "{etc}/init.d/barge"; {then}').stdout.strip()
        self.assertEqual(run('set -- $command_args; echo $5'), '33')
        self.assertEqual(set(run('depend').split()), {'need', 'net', 'localmount'})
        table = self.tmp / 'table'
        table.touch()
        for name, conf, ok in (('defaults', {}, 0), ('no BARGE_DIR', {'BARGE_DIR': self.tmp / 'absent'}, 1), ('a table', {'BARGE_EXPORTS': table}, 0),
                               ('no table', {'BARGE_EXPORTS': self.tmp / 'absent'}, 1), ('table switched off', {'BARGE_EXPORTS': 0}, 0)):
            with self.subTest(name):
                out = run('start_pre; echo $?', BARGE_STATE='/state', **conf).splitlines()
                self.assertEqual((out[0], out[-1], len(out)), ('checkpath -d -m 0700 /state', str(ok), 2 + ok))

    def cutover(self, **env):
        """Run cutover.sh on stub hosts; its exit code and what was called."""
        for host, mounts in dict(mac='/Volumes/backups /Volumes/private', asus='/mnt/movies /mnt/tvshows /mnt/media /mnt/private /mnt/books').items():
            (self.tmp / f'mounts-{host}').write_text(''.join(f'nas on {m} nfs rw\n' for m in mounts.split()))
        (self.tmp / 'port').write_text('nfs')
        self.calls()
        code = self.run_in('bash', str(REPO / 'nas/openrc/cutover.sh'), HOST='mac', **env).returncode
        return code, self.calls()

    @unittest.skipUnless(shutil.which('bash'), 'cutover.sh needs bash')
    def test_cutover(self):
        """SV-08: consumers and mounts go before nfsd, barge starts on a free port only, and nothing goes on after a failure."""
        real = shutil.which('grep')
        gone = f'[ "$1" != "$STUCK" ] || exit 1; {real} -v " $1 " "$T/mounts-$HOST" >"$T/left"; cat "$T/left" >"$T/mounts-$HOST"'
        self.tools('sh', 'bash', 'cat', 'head',
                   ssh='case $1 in laptop-asus) h=asus ;; nas-root) h=nas ;; *) exit 99 ;; esac; shift; HOST=$h H="$h: " exec sh -c "$*"',
                   umount=gone, diskutil=gone.replace('$1', '$3'), mount='[ $# -gt 0 ] || cat "$T/mounts-$HOST"',
                   sudo='case $1 in mount) echo "nas on nfs4" >>"$T/mounts-mac" ;; esac',
                   grep=f'for f; do :; done; if [ "$f" = /proc/mounts ]; then eval "set -- $1 \\"$2\\""; [ "$1" = -q ] || set -- "$1"; '
                        f'exec {real} "$@" "$T/mounts-$HOST"; fi; exec {real} "$@"',
                   rc_service='case "$1 $2" in "nfs stop") [ -n "$BUSY" ] || : >"$T/port" ;; "barge start") echo barge >"$T/port" ;; esac',
                   netstat='[ ! -s "$T/port" ] || echo "tcp 0 0 0.0.0.0:2049 0.0.0.0:* LISTEN"',
                   **dict.fromkeys(('systemctl', 'rc_update', 'git', 'ls', 'touch', 'rm', 'sleep', 'tail'), ''))
        infra = self.tmp / 'projects/infra/services/nixos-laptop-asus'
        infra.mkdir(parents=True)
        (infra / 'deploy.sh').write_text('#!/bin/sh\necho "deploy $*" >>"$LOG"; echo "nas on /mnt/movies nfs4 rw" >>"$T/mounts-asus"\n')
        (infra / 'deploy.sh').chmod(0o755)
        code, calls = self.cutover()
        self.assertEqual(code, 0, calls)
        at = [next((i for i, c in enumerate(calls) if re.search(step, c)), step) for step in (
            r'^asus: systemctl stop .*jellyfin', r'^asus: umount /mnt/movies', r'^asus: umount /mnt/books', r'^umount /Volumes/backups', r'^umount /Volumes/private',
            r'^nas: rc-service nfs stop', r'^nas: netstat', r'^nas: rc-update add barge default', r'^nas: rc-service barge start', r'^deploy switch',
            r'^asus: systemctl start .*jellyfin', r'^sudo mount .*vers=4\.1.*/Volumes/backups', r'^sudo mount .*vers=4\.1.*/Volumes/private')]
        self.assertEqual([i for i in at if isinstance(i, str)], [])
        self.assertEqual(at, sorted(at), calls)
        for stuck in '/mnt/movies', '/mnt/books', '/Volumes/backups', '/Volumes/private':
            with self.subTest(stuck=stuck):
                code, calls = self.cutover(STUCK=stuck)
                self.assertEqual((code != 0, [c for c in calls if c.startswith('nas:')]), (True, []))
        with self.subTest('port 2049 stays busy'):
            code, calls = self.cutover(BUSY=1)
            self.assertEqual((code != 0, [c for c in calls if re.match('nas: rc-.* barge|deploy', c)]), (True, []))
        rollback = (REPO / 'nas/openrc/cutover.sh').read_text().partition('# Rollback')[2]
        for step in 'rc-service barge stop', 'rc-update add nfs default', 'rc-service nfs start': self.assertIn(step, rollback)


if __name__ == '__main__':
    unittest.main()
