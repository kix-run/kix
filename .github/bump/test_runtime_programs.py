"""Tests for runtime_programs.py. They ask no upstream."""

import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import runtime_programs as rp

ROOT = Path(__file__).parents[2]
FOUND = ["v4.4.1", "v4.4.0", "v4.3.4", "v4.3.3", "v3.22.3", "v4.5.0-rc.1"]
HELM = {"3": {"version": "3.22.2"}, "4": {"version": "4.3.3"}}


class Newest(unittest.TestCase):
    def test_a_program_moves_to_the_newest_release(self):
        self.assertEqual(rp.newest(FOUND, "4.3.3"), "4.4.1")

    def test_helm_stays_on_its_minor_version(self):
        for pinned, want in (("4.3.3", "4.3.4"), ("3.22.2", "3.22.3")):
            self.assertEqual(rp.newest(FOUND, pinned, rp.same_minor(pinned)), want)

    def test_a_program_never_moves_back(self):
        self.assertEqual(rp.newest(["v1.37.4", "v1.36.8"], "1.38.0"), "1.38.0")


class NewHelm(unittest.TestCase):
    def test_the_newest_release_of_a_new_minor_is_named(self):
        self.assertEqual(rp.new_helm_minors(FOUND, HELM), ["4.4.1"])

    def test_a_patch_release_is_not_named(self):
        self.assertEqual(rp.new_helm_minors(["v4.3.4", "v3.22.3"], HELM), [])

    def test_a_new_major_is_named(self):
        self.assertEqual(rp.new_helm_minors(["v5.0.0", "v4.3.3"], HELM), ["5.0.0"])


class Files(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        for path in (rp.HELM, rp.RELEASES, rp.PROGRAMS):
            (Path(folder.name) / path).parent.mkdir(parents=True, exist_ok=True)
            (Path(folder.name) / path).write_text((ROOT / path).read_text())
        (Path(folder.name) / "changes").mkdir()
        os.chdir(folder.name)

    def run_with(self, tags):
        def get(url):
            if url.endswith("LICENSE"):
                return b"text"
            if url.endswith(".checksums.txt"):
                v = url.split("/")[-1].removeprefix("sops-v").split(".checksums")[0]
                names = (p.replace("-", ".") for p in rp.PLATFORMS.values())
                return "".join(f"{'b' * 64}  sops-v{v}.{n}\n" for n in names).encode()
            return b"a" * 64 + b"  file\n"

        with (
            mock.patch.object(rp, "tags", lambda repository: tags.get(repository, [])),
            mock.patch.object(rp, "get", get),
        ):
            return rp.main()

    def test_nothing_newer_writes_nothing(self):
        before = rp.PROGRAMS.read_text()
        self.run_with({})
        self.assertEqual(rp.PROGRAMS.read_text(), before)
        self.assertFalse(rp.RECORD.exists())

    def test_each_file_gets_the_new_versions(self):
        self.run_with({"getsops/sops": ["v99.0.0"]})
        sops = json.loads(rp.RELEASES.read_text())["sops"]
        self.assertEqual(sops["version"], "99.0.0")
        self.assertEqual(set(sops["hashes"].values()), {rp.sri("b" * 64)})
        programs = json.loads(rp.PROGRAMS.read_text())
        self.assertEqual(programs["sops"], ["99.0.0"])
        self.assertEqual(
            programs["nix"], json.loads((ROOT / rp.PROGRAMS).read_text())["nix"]
        )
        self.assertIn("sops 99.0.0", rp.RECORD.read_text())


if __name__ == "__main__":
    unittest.main()
