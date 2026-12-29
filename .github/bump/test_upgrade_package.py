"""Tests for scripts/upgrade-package.py."""

import contextlib
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location(
    "upgrade_package", HERE.parents[1] / "scripts/upgrade-package.py"
)
up = importlib.util.module_from_spec(spec)
spec.loader.exec_module(up)

RECORD = '+++\nkind = "{}"\npackages = ["thing"]\n+++\n{}\n'


def result(old=True, new=True, back=True, again=True, data="x"):
    names = zip(up.STEPS, (old, new, back, again))
    return {
        "cluster": "thing",
        "old": {},
        "new": {"build": "sum"},
        "data": data,
        "steps": [{"step": n, "passed": p} for n, p in names if p is not None],
    }


class Passed(unittest.TestCase):
    def test_only_going_back_may_fail(self):
        self.assertTrue(up.passed(result()))
        self.assertTrue(up.passed(result(back=False, again=False)))
        self.assertFalse(up.passed(result(again=False)))
        self.assertFalse(up.passed(result(new=False, back=None, again=None)))
        self.assertFalse(up.passed(result(new=None, back=None, again=None)))

    def test_the_summary_names_what_failed_and_what_is_missing(self):
        text = up.summary(result(back=False, data=None))
        for part in ("Going back FAILS", "No data was written"):
            self.assertIn(part, text)

    def test_a_deploy_that_kix_stops_is_a_way_back_that_fails(self):
        stops = result(back=False)
        stops["steps"][2] |= {"deploy": "failed", "error": "[K3398] too old\nexit 1"}
        self.assertTrue(up.passed(stops))
        self.assertIn("the deploy stops: [K3398] too old", up.summary(stops))
        self.assertNotIn("repairs", up.summary(stops))

    def test_the_error_with_an_id_is_kept_although_advice_follows(self):
        log = "Connecting\n\n[K3398] Deploy stopped: old\nNothing was applied.\n"
        log += "\n".join(f"  - advice {i}" for i in range(9))
        self.assertTrue(up.why_stopped(log).startswith("[K3398] Deploy stopped"))
        self.assertEqual(up.why_stopped("a timeout\nexit 1"), "")

    def test_a_rule_inside_a_new_field_says_which_kubernetes_it_needs(self):
        def crd(spec):
            schema = {"properties": {"spec": {"properties": spec}}}
            version = {"name": "v1", "schema": {"openAPIV3Schema": schema}}
            return {"spec": {"versions": [version]}}

        def field(rule):
            inner = {"x-kubernetes-validations": [{"rule": rule}]}
            return {"limit": {"properties": {"ratio": inner}}}

        def lines(rule, before=None):
            old = crd(field(before) if before else {})
            return "\n".join(up.changed_fields("things.json", old, crd(field(rule))))

        rule = "quantity(string(self)).isLessThan(quantity('1'))"
        self.assertIn("NEEDS Kubernetes 1.29", lines(rule))
        self.assertIn(".spec.limit.ratio: quantity(", lines(rule))
        self.assertNotIn("NEEDS", lines(rule, before="isQuantity(self)"))
        self.assertNotIn("NEEDS", lines("self != 'quantity(1)' && has(self.ip)"))

    def test_a_fix_in_an_older_line_is_not_a_fix_in_the_target(self):
        notes = {
            "13.3.4": "Fix CVE-2026-10001 and CVE-2026-10002",
            "13.4.0": "Fix CVE-2026-10002 and CVE-2026-10003",
        }
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            up.security_ids(notes, "13.4.0")
        own, other = out.getvalue().split("ONLY IN THE NOTES")
        self.assertIn("CVE-2026-10002, CVE-2026-10003", own)
        self.assertIn("CVE-2026-10001\n", other)
        self.assertNotIn("CVE-2026-10002", other)


class Advisories(unittest.TestCase):
    def fixed(self, old, new, *patched, ids=(), cve=None):
        found = {
            "ghsa_id": "GHSA-aaaa-bbbb-cccc",
            "cve_id": cve,
            "vulnerabilities": [{"patched_versions": x} for x in patched],
        }
        return up.fixed_in(found, up.numbers(old), up.numbers(new), ids)

    def test_fixed_between_the_two_versions(self):
        self.assertEqual(self.fixed("2.15.0", "3.0.0", "3.0.0"), ([3, 0, 0], True))
        self.assertIsNone(self.fixed("2.15.0", "3.0.0", "2.15.0"))
        self.assertIsNone(self.fixed("2.15.0", "3.0.0", None, ""))

    def test_the_target_line_gets_its_fix_later(self):
        """13.3.4 has the fix, and 13.4.0 came out before it."""
        fixed = self.fixed("13.3.2", "13.4.0", "13.3.4, 13.4.1")
        self.assertEqual(fixed, ([13, 4, 1], False))

    def test_the_notes_name_an_advisory_without_a_version(self):
        fixed = self.fixed("9.2.1", "9.2.2", "", cve="CVE-2026-1", ids={"CVE-2026-1"})
        self.assertEqual(fixed, ([9, 2, 2], True))
        self.assertIsNone(self.fixed("9.2.1", "9.2.2", "", ids={"CVE-2026-1"}))

    def test_what_stands_before_the_version_in_a_tag(self):
        for tag, new, prefix in (
            ("n8n@3.7.6", "3.7.6", "n8n@"),
            ("v3.0.0", "3.0.0", "v"),
            ("9.2.2", "9.2.2", ""),
            ("REL_17_2", "17.2", "REL_"),
        ):
            self.assertEqual(up.tag_parts(Namespace(tag=tag, new=new))[1], prefix)


class Notes(unittest.TestCase):
    def test_what_stands_under_a_heading_on_breaking_changes(self):
        text = "### Features\n- A\n### Breaking changes\n\n- **API:** Drop x\n* B\n### Fixes\n- C"
        self.assertEqual(up.under_breaking(text), ["API:** Drop x", "B"])

    def test_a_changelog_elsewhere(self):
        text = (
            "[Full Changelog](https://example.org/changelog/66#v661)\n"
            "**Full Changelog**: https://github.com/a/b/compare/v1...v2"
        )
        self.assertEqual(up.changelogs(text), ["https://example.org/changelog/66#v661"])


class Wait(unittest.TestCase):
    def test_it_returns_when_the_process_ends_and_prints_the_end_of_its_log(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "log"
            command = f"echo first; sleep 1; echo last > {log}"
            process = subprocess.Popen(["sh", "-c", command], stdout=log.open("w"))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                up.wait(Namespace(process=process.pid, log=log))
            process.wait()
        self.assertIn("has ended", out.getvalue())
        self.assertIn("last", out.getvalue())


class Killed(unittest.TestCase):
    def test_a_ready_pod_that_was_killed_for_memory(self):
        def killed(**status):
            status = {"name": "c", "restartCount": 0} | status
            meta = {"namespace": "a", "name": "p"}
            pod = {"metadata": meta, "status": {"containerStatuses": [status]}}
            return up.killed([pod])

        for reason, found in (("OOMKilled", ["a/p/c, restarts: 4"]), ("Error", [])):
            end = {"terminated": {"reason": reason}}
            self.assertEqual(killed(lastState=end, restartCount=4), found)
            self.assertEqual(killed(state=end, restartCount=4), found)


class Risk(unittest.TestCase):
    def risk(self, old, new, text="{ }", name="thing"):
        with tempfile.TemporaryDirectory() as parent:
            folder = Path(parent, name)
            folder.mkdir()
            (folder / "default.nix").write_text(text)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                up.risk(Namespace(old=old, new=new, folders=[str(folder)], base=None))
            return out.getvalue().strip().removeprefix(str(folder))

    def test_versions(self):
        self.assertEqual(self.risk("v1.2.3", "1.3.0"), "")
        self.assertIn("major", self.risk("1.9.0", "2.0.0"))
        self.assertIn("minor", self.risk("1.2.0", "1.4.0"))

    def test_data(self):
        self.assertIn("stores data", self.risk("1.2.3", "1.2.4", "dataVersion = 1;"))

    def test_an_operator(self):
        self.assertIn("operator", self.risk("1.2.3", "1.2.4", name="db-operator"))


class StoresData(unittest.TestCase):
    def stores(self, text, name="thing"):
        with tempfile.TemporaryDirectory() as parent:
            folder = Path(parent, name)
            folder.mkdir()
            (folder / "default.nix").write_text(text)
            return up.stores_data([folder])

    def test_text(self):
        self.assertTrue(self.stores("dataVersion = 1;"))
        self.assertTrue(self.stores("(kix.mount.pvc storage { })"))
        self.assertTrue(self.stores('kind = "PersistentVolumeClaim";'))
        self.assertTrue(self.stores("kix.contracts.experimental.mongodbDatabase"))
        self.assertFalse(self.stores("# kix.mount.pvc\n(kix.mount.emptyDir { })"))

    def test_an_operator_names_the_volumes_of_other_pods(self):
        self.assertFalse(self.stores("volumeClaimTemplates = [ ];", "db-operator"))
        self.assertTrue(self.stores("dataVersion = 1;", "db-operator"))

    def test_packages(self):
        def of(name):
            return up.stores_data((HERE.parents[1] / "kix/packages").glob(f"*/{name}"))

        for name in ("garage", "grafana", "loki", "plausible", "prometheus", "tempo"):
            self.assertTrue(of(name), name)
        for name in ("descheduler", "traefik", "cnpg-operator"):
            self.assertFalse(of(name), name)


class CannotTest(unittest.TestCase):
    """Decide from the clusters of a commit whether `test` can test a package."""

    FILES = {
        ".github/bump/sources.toml": '[a]\npackages = ["thing"]\n'
        '[b]\npackages = ["experimental.cloudy"]\nkind-limit = "it needs an account"\n',
        "clusters/approvals.nix": "{ thing = 1; own = 1; }",
        "clusters/shared.nix": "packages.thing # own",
        "clusters/test-thing.nix": "import ./shared.nix (import ./approvals.nix)",
        "clusters/test-thing.kind.json": "{}",
        "clusters/test-own.nix": "packages.experimental.own packages.thing-other",
        "clusters/test-own.kind.json": '{"script": "scripts/kind-own.sh"}',
        "clusters/test-cloudy.nix": "packages.experimental.cloudy",
        "clusters/test-cloudy.kind.json": "{}",
        "clusters/test-no-kind.nix": "packages.elsewhere",
    }

    def why(self, folder):
        return up.why_not_testable(self.FILES, f"kix/packages/{folder}")

    def test_an_ordinary_cluster_can_name_the_package_in_an_import(self):
        self.assertEqual(self.why("stable/thing"), "")

    def test_a_cluster_with_its_own_script_cannot(self):
        self.assertIn("scripts/kind-own.sh", self.why("experimental/own"))

    def test_a_kind_limit_counts_although_a_cluster_exists(self):
        self.assertIn("it needs an account", self.why("experimental/cloudy"))

    def test_a_cluster_without_kind_data_does_not_count(self):
        self.assertIn("no test cluster", self.why("stable/elsewhere"))


class CannotTestCommit(unittest.TestCase):
    def test_a_cluster_in_a_folder_of_its_own_counts(self):
        with tempfile.TemporaryDirectory() as folder:
            tree = Path(folder)
            (tree / ".github/bump").mkdir(parents=True)
            (tree / ".github/bump/sources.toml").write_text("")
            (tree / "clusters/many").mkdir(parents=True)
            (tree / "clusters/many/main.nix").write_text("packages.thing")
            (tree / "clusters/many/main.kind.json").write_text("{}")
            out = io.StringIO()
            with (
                contextlib.redirect_stdout(out),
                mock.patch.object(up, "checkout", contextlib.nullcontext),
            ):
                args = Namespace(commit=tree, folder="kix/packages/stable/thing")
                up.cannot_test(args)
        self.assertEqual(out.getvalue(), "")


class Check(unittest.TestCase):
    """Hold an update in a small repository against a result."""

    def check(self, outcome, record, package="{ }", build="sum"):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)

            def git(*args):
                config = ["-c", "user.name=t", "-c", "user.email=t@example.org"]
                config += [
                    "-c",
                    "commit.gpgsign=false",
                    "-c",
                    "core.hooksPath=/dev/null",
                ]
                subprocess.run(["git", *config, *args], cwd=root, check=True)

            git("init", "-q", "-b", "main")
            git("commit", "-q", "--allow-empty", "-m", "base")
            nix = root / "kix/packages/stable/thing/default.nix"
            nix.parent.mkdir(parents=True)
            nix.write_text(package)
            (root / "changes").mkdir()
            (root / "changes/bump.md").write_text(record)
            git("add", "-A")
            git("commit", "-q", "-m", "update")
            (root / "result.json").write_text(json.dumps(outcome))
            out, before = io.StringIO(), os.getcwd()
            os.chdir(root)
            try:
                with (
                    contextlib.redirect_stdout(out),
                    mock.patch.object(up, "built", return_value=(build, None)),
                ):
                    status = up.check(Namespace(base="HEAD^", result="result.json"))
            finally:
                os.chdir(before)
            return status, out.getvalue()

    def test_a_passed_test_is_enough(self):
        self.assertEqual(self.check(result(), RECORD.format("changed", "New."))[0], 0)

    def test_words_are_shown_and_do_not_fail(self):
        status, text = self.check(
            result(), RECORD.format("changed", "Going back was tested.")
        )
        self.assertEqual(status, 0)
        self.assertIn("changes/bump.md: Going back was tested.", text)

    def test_a_failed_way_back_needs_a_silent_record(self):
        bad = result(back=False, again=False)
        self.assertEqual(self.check(bad, RECORD.format("changed", "New."))[0], 1)
        self.assertEqual(self.check(bad, RECORD.format("silent", "New."))[0], 0)

    def test_a_later_change_needs_a_new_test(self):
        status, text = self.check(
            result(), RECORD.format("changed", "New."), build="other"
        )
        self.assertEqual(status, 1)
        self.assertIn("changed after the test", text)


class Fields(unittest.TestCase):
    def test_changed_fields(self):
        def crd(**fields):
            schema = {"openAPIV3Schema": {"properties": fields}}
            return {"spec": {"versions": [{"name": "v1", "schema": schema}]}}

        found = up.changed_fields(
            "x.json",
            crd(gone={"type": "string"}, moved={"default": 180}),
            crd(moved={"default": 0}, new={"properties": {"inner": {}}}),
        )
        self.assertEqual(
            found,
            [
                "REMOVED: x v1 .gone",
                'changed: x v1 .moved: {"default": 180} -> {"default": 0}',
                "added: x v1 .new",
            ],
        )


if __name__ == "__main__":
    unittest.main()
