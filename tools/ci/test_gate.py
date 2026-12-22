"""The merge gate (hooks/): main takes no commit whose checks fail, by whatever command it moves."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HOOKS = Path(__file__).resolve().parents[2] / "hooks"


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


if __name__ == "__main__":
    unittest.main()
