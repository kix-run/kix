"""Tests for check-paths.sh, which limits the files a version bump may change."""

import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "check-paths.sh"


class CheckPaths(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = Path(folder.name)
        self.git("init", "-q")
        self.commit("README.md")
        self.base = self.git("rev-parse", "HEAD")

    def git(self, *args):
        config = [
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@example.com",
            "-c",
            "commit.gpgsign=false",
        ]
        done = subprocess.run(
            ["git", *config, *args],
            cwd=self.repo,
            check=True,
            capture_output=True,
            text=True,
        )
        return done.stdout.strip()

    def commit(self, name):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("x\n")
        self.git("add", "-A")
        self.git("commit", "-q", "--no-verify", "-m", name)

    def check(self, base, place="kix/packages/a"):
        return subprocess.run(
            [SCRIPT, base, place], cwd=self.repo, capture_output=True
        ).returncode

    def test_the_package_may_change(self):
        self.commit("kix/packages/a/default.nix")
        self.assertEqual(self.check(self.base), 0)

    def test_another_file_is_refused(self):
        self.commit(".github/workflows/x.yml")
        self.assertEqual(self.check(self.base), 1)

    def test_a_file_allows_only_itself(self):
        self.commit("kix/lib/versions.json")
        self.assertEqual(self.check(self.base, "kix/lib/versions.json"), 0)
        self.commit("kix/lib/default.nix")
        self.assertEqual(self.check(self.base, "kix/lib/versions.json"), 1)

    def test_a_base_that_git_cannot_read_is_refused(self):
        self.commit(".github/workflows/x.yml")
        self.assertNotEqual(self.check("0" * 39 + "1"), 0)


if __name__ == "__main__":
    unittest.main()
