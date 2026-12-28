"""Tests for judge.py. They run no agent and ask no registry.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import subprocess
import tempfile
import unittest
from pathlib import Path

import judge

ROUTINE = "### Outcome\nupgraded\nRisk: routine. A patch.\n"
GOOD = {"verdict": "good", "tested": ["a"], "not_tested": [], "findings": []}


def activation(minute, commit, phase="Superseded", dirty=False):
    receipt = {
        "deployedAt": f"2026-01-01T00:{minute:02}:00Z",
        "source": {"gitCommit": commit, "dirty": dirty},
    }
    return {"status": {"phase": phase, "receipt": receipt}}


class WhyTest(unittest.TestCase):
    def why(self, new="1.2.4", report=ROUTINE, moved=(), headers=(), data=False):
        return len(judge.why("1.2.3", new, report, list(moved), headers, data))

    def test_a_routine_update_needs_no_judge(self):
        self.assertEqual(self.why(), 0)
        self.assertEqual(self.why(new="1.3.0"), 0)

    def test_each_reason_counts(self):
        self.assertEqual(self.why(new="2.0.0"), 1)
        self.assertEqual(self.why(data=True), 1)
        self.assertEqual(self.why(headers=[{"touches-data": True}]), 1)
        self.assertEqual(self.why(moved=["r.io/a"]), 1)
        self.assertEqual(self.why(report="Risk: risky."), 1)
        self.assertEqual(self.why(report=""), 1)


class NamedTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name
        subprocess.run(["git", "init", "-q", self.folder], check=True)

    def missing(self, text, *images):
        Path(self.folder, "deploy.yaml").write_text(text)
        subprocess.run(["git", "-C", self.folder, "add", "-A"], check=True)
        return judge.not_named(self.folder, images)

    def test_an_image_in_upstreams_files(self):
        text = "image: ghcr.io/demo/app:v1\nother: demo/web@sha256:1\n"
        self.assertEqual(self.missing(text, "ghcr.io/demo/app"), [])
        self.assertEqual(self.missing(text, "docker.io/demo/web"), [])

    def test_a_longer_name_is_another_image(self):
        text = "image: ghcr.io/demo/app-evil:v1\nimage: ghcr.io/x/demo/web\n"
        images = ["ghcr.io/demo/app", "docker.io/demo/web"]
        self.assertEqual(self.missing(text, *images), images)


class DeployedTest(unittest.TestCase):
    def order(self, *activations):
        return judge.deployed_in_order(activations, "old", "new")

    def test_the_old_version_and_then_the_update(self):
        old, new = activation(1, "old"), activation(5, "new", "Active")
        self.assertTrue(self.order(new, old))
        self.assertTrue(self.order(activation(1, "old", dirty=True), new))
        # Going back after the test deploys the old version once more.
        back = activation(9, "old", "Active")
        self.assertTrue(self.order(old, activation(5, "new"), back))

    def test_anything_else_is_no_upgrade(self):
        old, new = activation(5, "old"), activation(1, "new")
        self.assertFalse(self.order(old, new))
        self.assertFalse(self.order(old))
        self.assertFalse(self.order(new))
        self.assertFalse(self.order())
        self.assertFalse(self.order(old, activation(9, "new", dirty=True)))
        self.assertFalse(self.order(old, activation(9, "new", "Failed")))
        self.assertFalse(self.order(old, {"status": {"phase": "Active"}}))


class JudgedTest(unittest.TestCase):
    def verdict(self, verdict, evidence=True, headers=(), data=False):
        return judge.judged(verdict, evidence, headers, data)["verdict"]

    def test_a_good_verdict_needs_the_records_of_the_test(self):
        self.assertEqual(self.verdict(GOOD), "good")
        self.assertEqual(self.verdict(GOOD, evidence=False), "repair")

    def test_a_package_that_kind_cannot_run(self):
        def check(verdict=GOOD, evidence=False, **more):
            return judge.judged(verdict, evidence, [], limit="no account", **more)

        out = check(data=False)
        self.assertEqual(out["verdict"], "good")
        self.assertIn("no account", out["not_tested"][0])
        self.assertEqual(check(data=False, step="major")["verdict"], "good")
        self.assertEqual(check(data=True)["verdict"], "good")
        out = check(data=True, step="minor")
        self.assertEqual(out["verdict"], "keep")
        self.assertIn("no account", out["findings"][0])
        # The records count when there are some.
        out = check(evidence=True, data=True, step="minor")
        self.assertEqual((out["verdict"], out["not_tested"]), ("good", []))
        self.assertEqual(check({"verdict": "repair"}, data=False)["verdict"], "repair")

    def test_stored_data_that_changes_needs_a_data_version(self):
        changed = [{"touches-data": True}]
        self.assertEqual(self.verdict(GOOD, headers=changed), "repair")
        self.assertEqual(self.verdict(GOOD, headers=changed, data=True), "good")

    def test_no_verdict_is_not_good(self):
        for verdict in (None, [], {}, {"verdict": "GOOD"}, {"verdict": ["good"]}):
            self.assertEqual(self.verdict(verdict), "repair")

    def test_keep_stays_keep(self):
        self.assertEqual(
            self.verdict(GOOD | {"verdict": "keep"}, evidence=False), "keep"
        )


if __name__ == "__main__":
    unittest.main()
