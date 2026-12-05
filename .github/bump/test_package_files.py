"""Tests for package_files.py. They need `nix-instantiate` on PATH.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import tempfile
import unittest
from pathlib import Path

from package_files import files_read


class FilesReadTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.packages = self.root / "kix" / "packages" / "experimental"

    def write(self, path, text):
        path = self.root / path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def read(self, package):
        return files_read(self.packages / package, self.root)

    def test_a_package_reads_another_packages_release_file(self):
        self.write("kix/packages/experimental/logs/agent.nix", '{ version = "1.0"; }\n')
        self.write(
            "kix/packages/experimental/loki/default.nix",
            "{ ... }: { agent = import ../logs/agent.nix; }\n",
        )
        self.assertEqual(
            self.read("loki"), ["kix/packages/experimental/logs/agent.nix"]
        )

    def test_files_the_shared_file_reads_count_too(self):
        self.write("kix/packages/experimental/logs/check.py", "print()\n")
        self.write(
            "kix/packages/experimental/logs/agent.nix", "{ check = ./check.py; }\n"
        )
        self.write(
            "kix/packages/experimental/loki/default.nix",
            "import ../logs/agent.nix\n",
        )
        self.assertEqual(
            self.read("loki"),
            [
                "kix/packages/experimental/logs/agent.nix",
                "kix/packages/experimental/logs/check.py",
            ],
        )

    def test_a_folder_import_reads_its_default_nix(self):
        self.write("kix/packages/experimental/logs/default.nix", "{ }\n")
        self.write("kix/packages/experimental/loki/default.nix", "import ../logs\n")
        self.assertEqual(
            self.read("loki"), ["kix/packages/experimental/logs/default.nix"]
        )

    def test_comments_strings_and_own_files_do_not_count(self):
        self.write("kix/packages/experimental/logs/agent.nix", "{ }\n")
        self.write("kix/packages/experimental/loki/part.nix", "{ }\n")
        self.write(
            "kix/packages/experimental/loki/default.nix",
            "# Vector comes from ../logs/agent.nix.\n"
            '{ url = "../logs/agent.nix"; part = import ./part.nix; }\n',
        )
        self.assertEqual(self.read("loki"), [])

    def test_the_library_is_not_part_of_a_package(self):
        self.write("kix/lib/core/error.nix", "{ }\n")
        self.write(
            "kix/packages/experimental/loki/default.nix",
            "import ../../../lib/core/error.nix\n",
        )
        self.assertEqual(self.read("loki"), [])

    def test_the_pipe_operator_parses(self):
        self.write("kix/packages/experimental/logs/agent.nix", "{ }\n")
        self.write(
            "kix/packages/experimental/loki/default.nix",
            "[ (import ../logs/agent.nix) ] |> builtins.length\n",
        )
        self.assertEqual(
            self.read("loki"), ["kix/packages/experimental/logs/agent.nix"]
        )


if __name__ == "__main__":
    unittest.main()
