"""Tests for second_review.py, in a repository of their own.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import second_review

PACKAGE = "kix/packages/stable/demo"
RECORD = '+++\nkind = "silent"\npackages = ["demo"]\n+++\nDo this first.\n'


def without_comments(text):
    """Stand in for nix-instantiate, which the test machine may not have."""
    lines = text.decode().splitlines()
    return [line for line in lines if not line.lstrip().startswith("#")]


class SecondReviewTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(folder.name)
        patch = mock.patch.object(second_review, "nix_code", without_comments)
        patch.start()
        self.addCleanup(patch.stop)
        self.git("init", "-q")
        self.write("changes/other.md", RECORD)
        self.write(f"{PACKAGE}/default.nix", "# Upgrades: old\n{ v = 1; }\n")
        self.base = self.commit()
        self.write("changes/bump.md", RECORD)
        self.write(f"{PACKAGE}/default.nix", "# Upgrades: new\n{ v = 2; }\n")
        self.first = self.commit()

    def git(self, *args):
        identity = ["-c", "user.name=t", "-c", "user.email=t@example.com"]
        off = ["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"]
        command = ["git", *identity, *off, *args]
        done = subprocess.run(command, check=True, capture_output=True, text=True)
        return done.stdout.strip()

    def write(self, path, text):
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_text(text)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "x")
        return self.git("rev-parse", "HEAD")

    def beyond(self):
        self.commit()
        return second_review.beyond_text(self.base, self.first, [PACKAGE])

    def test_corrected_text_is_allowed(self):
        self.write("changes/bump.md", RECORD.replace("first", "after the upgrade"))
        self.write(f"{PACKAGE}/default.nix", "# Upgrades: better\n{ v = 2; }\n")
        self.assertEqual(self.beyond(), [])

    def test_no_change_is_allowed(self):
        self.assertEqual(self.beyond(), [])

    def test_code_is_not_text(self):
        self.write(f"{PACKAGE}/default.nix", "# Upgrades: new\n{ v = 3; }\n")
        self.assertEqual(self.beyond(), [f"{PACKAGE}/default.nix"])

    def test_the_kind_of_a_record_is_not_text(self):
        self.write("changes/bump.md", RECORD.replace("silent", "changed"))
        self.assertEqual(self.beyond(), ["changes/bump.md"])

    def test_that_an_update_touches_data_can_only_be_added(self):
        more = RECORD.replace("\n+++\nDo", "\ntouches-data = true\n+++\nDo")
        self.write("changes/bump.md", more)
        self.assertEqual(self.beyond(), [])
        self.first = self.commit()
        self.write("changes/bump.md", RECORD)
        self.assertEqual(self.beyond(), ["changes/bump.md"])

    def test_a_broken_record_is_not_text(self):
        self.write("changes/bump.md", "no header\n")
        self.assertEqual(self.beyond(), ["changes/bump.md"])

    def test_files_the_update_does_not_own(self):
        self.write("changes/other.md", RECORD + "More.\n")
        self.write("changes/new.md", RECORD)
        self.write("kix/lib/tests/a.nix", "# text\n")
        Path("changes/bump.md").unlink()
        files = ["changes/bump.md", "changes/new.md", "changes/other.md"]
        self.assertEqual(self.beyond(), [*files, "kix/lib/tests/a.nix"])


if __name__ == "__main__":
    unittest.main()
