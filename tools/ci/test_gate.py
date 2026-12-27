"""The merge gate (hooks/): main takes no commit whose checks fail, by whatever command it moves; and what did not run is no pass."""
import fcntl
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import test_data

REPO = Path(__file__).resolve().parents[2]
HOOKS = REPO / "hooks"


@unittest.skipUnless(shutil.which("lockf"), "hooks/gate needs lockf (macOS)")
class GateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.repo = self.tmp / "repo"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env |= {"LOCAL_CI_STATE": str(self.tmp / "state"), "LOCAL_CI_QUIET": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                     "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
        subprocess.run(["git", "init", "-qb", "main", self.repo], env=self.env, check=True)
        shutil.copytree(HOOKS, self.repo / "hooks")
        # the gate of this repository is red when a file named "red" is there; every run leaves a line
        (self.repo / "hooks/ci.conf").write_text(
            f"NAME=gate-test\nGATE='echo run >>{self.tmp}/runs; test ! -e red || {{ echo FAILED red; false; }}'\nCMD=true\n")
        self.commit("base")
        self.git("config", "core.hooksPath", "hooks")
        self.base = self.head()

    def git(self, *args, ok=True):
        p = subprocess.run(["git", *args], cwd=self.repo, env=self.env, text=True, capture_output=True)
        if ok:
            self.assertEqual(0, p.returncode, p.stderr)
        return p

    def head(self, ref="main"):
        return self.git("rev-parse", ref).stdout.strip()

    def commit(self, name):
        (self.repo / name).write_text(name)
        self.git("add", "-A")
        self.git("commit", "-qm", name)

    def branch(self, name, *files):
        self.git("checkout", "-qb", name, "main")
        for f in files:
            self.commit(f)
        self.git("checkout", "-q", "main")

    def runs(self):
        p = self.tmp / "runs"
        return len(p.read_text().splitlines()) if p.exists() else 0

    def refused(self, *args):
        p = self.git(*args, ok=False)
        self.assertNotEqual(0, p.returncode, "the move went through")
        self.assertIn("FAILED", p.stderr)

    def test_commits_on_a_branch_run_nothing(self):
        self.branch("work", "red")
        self.assertEqual(0, self.runs())

    def test_red_is_refused_by_every_command(self):
        self.branch("work", "red")
        for args in (["merge", "--ff-only", "work"], ["merge", "--no-ff", "--no-edit", "work"], ["merge", "--no-verify", "--no-ff", "--no-edit", "work"],
                     ["reset", "--hard", "work"], ["update-ref", "refs/heads/main", "work"], ["branch", "-f", "side", "work"]):
            with self.subTest(args=args):
                if args[0] == "branch":  # main moved while another branch is checked out
                    self.git("checkout", "-q", "--detach")
                    args = ["branch", "-f", "main", "work"]
                self.refused(*args)
                self.assertEqual(self.base, self.head())
                self.git("merge", "--abort", ok=False)
                self.git("reset", "-q", "--hard", self.base)

    def test_red_commit_on_main_is_refused_without_verify_too(self):
        (self.repo / "red").write_text("")
        self.git("add", "red")
        self.refused("commit", "--no-verify", "-m", "red")
        self.assertEqual(self.base, self.head())

    def test_a_refused_merge_is_undone_as_the_message_says(self):
        self.branch("work", "red")
        self.refused("merge", "--no-ff", "--no-edit", "work")
        self.git("merge", "--abort")
        self.assertEqual("", self.git("status", "--porcelain").stdout)
        self.refused("merge", "--ff-only", "work")
        self.git("reset", "--merge")
        self.assertEqual("", self.git("status", "--porcelain").stdout)

    def test_green_passes_once_per_tree_and_a_rollback_is_free(self):
        self.branch("work", "green")
        self.git("merge", "-q", "--ff-only", "work")
        self.assertEqual(self.head("work"), self.head())
        self.assertEqual(1, self.runs())
        self.git("reset", "-q", "--hard", self.base)
        self.git("merge", "-q", "--no-ff", "--no-edit", "work")  # another commit, the same tree
        self.assertEqual(1, self.runs())

    def test_two_green_branches_that_are_red_together(self):
        conf = self.repo / "hooks/ci.conf"
        conf.write_text(conf.read_text().replace("test ! -e red", "! test -e a -a -e b"))
        self.commit("conf")
        self.branch("a", "a")
        self.branch("b", "b")
        self.git("merge", "-q", "--no-edit", "a")
        self.refused("merge", "--no-edit", "b")

    def test_a_push_to_a_remote_main_is_checked(self):
        remote = self.tmp / "remote.git"
        subprocess.run(["git", "init", "-q", "--bare", remote], env=self.env, check=True)
        self.branch("work", "red")
        self.git("push", "-q", str(remote), "work:work")
        self.refused("push", str(remote), "work:main")
        self.git("push", "-q", str(remote), "main:main")

    def test_the_gate_knows_the_state_directory(self):
        """gate.sh builds in a cache of its own there."""
        conf = self.repo / "hooks/ci.conf"
        conf.write_text(f"NAME=gate-test\nGATE='echo $LOCAL_CI_STATE >{self.tmp}/seen'\nCMD=true\n")
        self.branch("work", "green")
        self.git("merge", "-q", "--ff-only", "work")
        self.assertEqual(f'{self.tmp / "state"}\n', (self.tmp / "seen").read_text())


@unittest.skipUnless(shutil.which("git"), "needs git")
class NothingRan(test_data.StubGate):
    """gate.sh with stub tools: DL-14."""
    def failed(self, output):
        return re.findall(r"^FAILED (.*) \(", output, re.M)

    def test_a_test_run_without_a_passed_test(self):
        _, green, _ = self.check()
        tests = [step for step, ran in self.steps(green).items() if any(c.startswith(("run.py", "python3", "test ")) for c in ran)]
        self.assertEqual(9, len(tests), tests)
        for name, env in (("no output", {"COUNT": ""}), ("Zig finds none", {"COUNT": "All 0 tests passed."}), ("all skipped", {"COUNT": "0 passed; 7 skipped; 0 failed."}),
                          ("a failure, exit 0", {"COUNT": "3 passed; 0 skipped; 1 failed."}), ("passed, exit 1", {"CODE": 1}), ("the guest did not boot", {"COUNT": "", "CODE": 125})):
            with self.subTest(name):
                code, out, repo = self.check(**env)
                self.assertEqual((1, tests, False), (code, self.failed(out), (repo / "nas").exists()), out)

    def test_a_missing_tool(self):
        for tool, steps in {"openspec": ["openspec validate"], "uvx": ["ruff", "shellcheck"], "zsh": ["zsh -n"], "git": ["ruff", "shellcheck", "zsh -n"],
                            "python3": ["tools/ci tests", "wire mac"]}.items():
            with self.subTest(tool):
                (self.tmp / "bin" / tool).rename(self.tmp / "away")
                code, out, repo = self.check()
                (self.tmp / "away").rename(self.tmp / "bin" / tool)
                self.assertNotEqual(0, code)
                self.assertFalse((repo / "nas").exists())
                self.assertTrue(set(steps) <= set(self.failed(out)) or tool == "git", out)

    def test_the_cache_is_emptied(self):
        state = self.tmp / "state"
        for name, mb, kept in ("small", 3000, True), ("large", 3100, False):
            with self.subTest(name):
                old = state / "zig-cache/repo/old"
                old.parent.mkdir(parents=True, exist_ok=True)
                old.touch()
                (self.tmp / "caches").unlink(missing_ok=True)
                code, out, _ = self.check(LOCAL_CI_STATE=state, MB=mb)
                self.assertEqual((0, kept), (code, old.exists()), out)
                self.assertEqual({str(state / "zig-cache/repo")}, set((self.tmp / "caches").read_text().split()))


class Runner(unittest.TestCase):
    """tests/run.py and tools/vm/run.py, which gate.sh believes."""
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

    def run_tests(self, body, *options):
        """tests/run.py on a module with this body in a TestCase: its exit code and output."""
        d = Path(tempfile.mkdtemp(dir=self.tmp))
        if body is not None:
            (d / "test_it.py").write_text(f"import os, subprocess, time, unittest\nclass T(unittest.TestCase):\n {body}\n")
        p = subprocess.run([sys.executable, REPO / "tests/run.py", "-j", "2", *options, d], capture_output=True, text=True, timeout=60)
        return p.returncode, p.stdout

    def test_results(self):
        good = "def test_a(self): pass\n "
        for name, body, code, last in (
                ("no test file", None, 1, "0 passed; 0 skipped; 1 failed."),
                ("no test in it", "pass", 1, "0 passed; 0 skipped; 1 failed."),
                ("all skipped", "@unittest.skip('no')\n def test_a(self): pass", 1, "0 passed; 1 skipped; 1 failed."),
                ("passed", good, 0, "1 passed; 0 skipped; 0 failed."),
                ("some skipped", good + "@unittest.skip('no')\n def test_b(self): pass", 0, "1 passed; 1 skipped; 0 failed."),
                ("failed", good + "def test_b(self): self.fail('why')", 1, "1 passed; 0 skipped; 1 failed."),
                ("a row failed", good + "def test_b(self):\n  with self.subTest(1): self.fail('why')", 1, "1 passed; 0 skipped; 1 failed."),
                ("does not load", "import nothing_like_it", 1, "0 passed; 0 skipped; 1 failed.")):
            with self.subTest(name):
                got, out = self.run_tests(body)
                self.assertEqual((code, last), (got, out.splitlines()[-1]), out)
                self.assertEqual("why" in body if body else False, "why" in out, out)

    def test_a_process_that_dies(self):
        code, out = self.run_tests("def test_a(self): os._exit(0)")
        self.assertEqual((1, True), (code, "died" in out), out)

    def test_a_test_that_hangs(self):
        """It ends when the time is up, and what it started with it."""
        # The sleeper inherits a locked descriptor. It releases the lock
        # on exit, even if the dead child has yet to be reaped.
        lock = self.tmp / "held"
        code, out = self.run_tests(f"""def test_a(self):
  import fcntl
  with open({str(lock)!r}, 'w') as f:
   fcntl.flock(f, fcntl.LOCK_EX)
   subprocess.Popen(['sleep', '60'], pass_fds=(f.fileno(),))
  time.sleep(60)""", "--timeout", "3")
        self.assertEqual((1, True), (code, "not done after 3 s: test_it.T.test_a" in out), out)
        with lock.open() as f:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_a_guest_that_does_not_boot(self):
        shutil.copy(REPO / "tools/vm/run.py", self.tmp)
        (self.tmp / "image.sh").write_text("#!/bin/sh\necho /nowhere\n")
        (self.tmp / "image.sh").chmod(0o755)
        (self.tmp / "bin").mkdir()
        def boot():
            p = subprocess.run([sys.executable, self.tmp / "run.py", ".", "true"], env=os.environ | {"PATH": f"{self.tmp}/bin:/usr/bin:/bin"}, capture_output=True, text=True, timeout=30)
            return p.returncode
        self.assertNotEqual(0, boot())  # no QEMU here
        for code in 0, 1:
            qemu = self.tmp / "bin/qemu-system-aarch64"
            qemu.write_text(f"#!/bin/sh\necho no kernel; exit {code}\n")
            qemu.chmod(0o755)
            self.assertEqual(125, boot())


if __name__ == "__main__":
    unittest.main()
