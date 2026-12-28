"""Tests for batch.py. They ask GitHub nothing.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import datetime
import os
import unittest
import urllib.error
from unittest import mock

os.environ.setdefault("GH_TOKEN", "unused")
os.environ.setdefault("GITHUB_REPOSITORY", "kix-run/kix")

import batch  # noqa: E402 - batch reads the environment when it is imported


def run(name, conclusion="success", status="completed", suite=1):
    check = {"name": name, "status": status, "conclusion": conclusion}
    return check | {"check_suite": {"id": suite}}


def workflow(number, suite, workflow_id=7, **more):
    ids = {"id": number, "check_suite_id": suite, "workflow_id": workflow_id}
    return ids | more


class ChecksStateTest(unittest.TestCase):
    def state(self, runs, workflows=()):
        original = batch.api
        batch.api = lambda method, path, body=None: {
            "check_runs": runs,
            "workflow_runs": list(workflows),
        }
        self.addCleanup(setattr, batch, "api", original)
        return batch.checks_state("abc")

    # A bump changes a package folder and a change record. These are the
    # checks such a pull request gets: the CLI tests do not run for it.
    def test_a_package_only_bump_with_its_checks_green_has_passed(self):
        runs = [run(n) for n in ("changelog", "change-kind", "lib-tests", "lint")]
        self.assertEqual(self.state(runs), "passed")

    def test_checks_that_have_not_all_started_are_running(self):
        self.assertEqual(self.state([run("changelog"), run("lint")]), "running")

    def test_an_unfinished_check_is_running(self):
        runs = [run(n) for n in ("changelog", "change-kind")]
        runs.append(run("lib-tests", conclusion=None, status="in_progress"))
        self.assertEqual(self.state(runs), "running")

    def test_a_failed_check_fails_the_bump(self):
        runs = [run(n) for n in ("changelog", "change-kind", "lib-tests")]
        runs.append(run("test", conclusion="failure"))
        self.assertEqual(self.state(runs), "failed")

    def test_a_skipped_check_counts_as_passed(self):
        runs = [run(n) for n in ("changelog", "change-kind", "lib-tests")]
        runs.append(run("captures", conclusion="skipped"))
        self.assertEqual(self.state(runs), "passed")

    def test_only_the_newest_run_of_a_workflow_counts(self):
        runs = [run(n) for n in ("change-kind", "lib-tests")]
        cancelled = run("changelog", conclusion="cancelled", suite=2)
        passed = run("changelog", suite=3)
        old, new = workflow(10, 2), workflow(11, 3)
        for workflows in ([old, new], [new, old]):
            self.assertEqual(
                self.state([*runs, cancelled, passed], workflows), "passed"
            )
        # The newest run is the one that was cancelled.
        old, new = workflow(10, 3), workflow(11, 2)
        self.assertEqual(self.state([*runs, cancelled, passed], [old, new]), "failed")
        # Another workflow has a check of the same name.
        other = workflow(11, 3, workflow_id=8)
        self.assertEqual(
            self.state([*runs, cancelled, passed], [workflow(10, 2), other]), "failed"
        )


class SameTreeTest(unittest.TestCase):
    def same(self, body, tree):
        with mock.patch.object(batch, "api") as api:
            api.return_value = {"commit": {"tree": {"sha": tree}}}
            return batch.same_tree({"body": body, "head": {"sha": "abc"}})

    def test_only_the_files_that_were_checked(self):
        body = f"<!-- bump-tree: {'a' * 40} -->"
        self.assertTrue(self.same(body, "a" * 40))
        self.assertFalse(self.same(body, "b" * 40))
        self.assertFalse(self.same("", "a" * 40))
        self.assertFalse(self.same(None, "a" * 40))


def check(
    run_id, workflow_id, conclusion="success", attempt=1, ended=None, created=None
):
    """Return a run as GitHub's API describes it. Without a conclusion it runs."""
    return {
        "id": run_id,
        "workflow_id": workflow_id,
        "status": "completed" if conclusion else "in_progress",
        "conclusion": conclusion,
        "run_attempt": attempt,
        "updated_at": ended,
        "created_at": created or "2026-01-01T03",
    }


class FailedTest(unittest.TestCase):
    """A stand-in for GitHub that answers from `self.answers` and keeps the rest."""

    def setUp(self):
        self.sent, self.answers = [], {}

        def api(method, path, body=None, token=None):
            if method == "GET":
                return next(v for k, v in self.answers.items() if path.startswith(k))
            self.sent.append((method, path, body))

        patch = mock.patch.object(batch, "api", api)
        patch.start()
        self.addCleanup(patch.stop)

    def paths(self):
        return [(method, path) for method, path, _ in self.sent]

    def combined(self, *numbers, **more):
        body = f"<!-- bump-prs: {' '.join(map(str, numbers))} -->"
        return {"number": 9, "body": body, "merged_at": None} | more

    def test_failed_checks_run_again(self):
        noon = datetime.datetime(2026, 1, 1, 12, tzinfo=datetime.UTC)

        def again(attempt, ended, tries=3):
            self.sent.clear()
            failed = check(10, 1, "failure", attempt, ended)
            good = check(11, 2, "success", 1, ended)
            doing = batch.rerun_failed([failed, good], noon, tries)
            return bool(doing), self.paths()

        rerun = [("POST", "actions/runs/10/rerun-failed-jobs")]
        # The second run starts at once, and the third one after an outage.
        self.assertEqual(again(1, "2026-01-01T11:59:00Z"), (True, rerun))
        self.assertEqual(again(2, "2026-01-01T09:30:00Z"), (True, []))
        self.assertEqual(again(2, "2026-01-01T08:30:00Z"), (True, rerun))
        self.assertEqual(again(3, "2026-01-01T08:30:00Z"), (False, []))
        self.assertEqual(again(2, "2026-01-01T08:30:00Z", tries=2), (False, []))

    def test_an_update_is_opened_again_when_github_fails_at_first(self):
        states = []

        def api(method, path, body=None, token=None):
            states.append(body["state"])
            if states == ["closed", "open"]:
                raise urllib.error.URLError("GitHub is busy")

        with (
            mock.patch.object(batch, "api", api),
            mock.patch.object(batch.time, "sleep"),
            mock.patch.dict(os.environ, {"APP_TOKEN": "unused"}),
        ):
            batch.check_afresh(3)
        self.assertEqual(states, ["closed", "open", "open"])

    def test_which_run_on_main_counts(self):
        def on_main(*runs, before=None):
            found = batch.main_checks(runs, [check(1, 7), check(2, 8)], before)
            return found and found["id"]

        good, bad = check(20, 7), check(19, 7, "failure", created="2026-01-01T01")
        self.assertIsNone(on_main(good, bad, check(18, 8)))
        self.assertEqual(on_main(bad, check(18, 8)), 19)
        # A run that a newer push replaced says nothing.
        self.assertEqual(on_main(check(21, 7, "cancelled"), bad), 19)
        # A workflow that did not test the update does not count.
        self.assertIsNone(on_main(check(22, 9, "failure"), good))
        running = check(23, 8, None)
        self.assertEqual(on_main(running, good), 23)
        self.assertEqual(on_main(running, bad), 19)
        self.assertEqual(on_main(good, bad, before="2026-01-01T02"), 19)

    def test_updates_that_failed_together_stay_open(self):
        batch.split(self.combined(3, 4))
        self.assertEqual(
            self.paths(), [("POST", "issues/9/comments"), ("PATCH", "pulls/9")]
        )

    def test_an_update_that_failed_alone_is_closed(self):
        batch.split(self.combined(3))
        self.assertIn(("PATCH", "pulls/3"), self.paths())
        self.assertIn(("PATCH", "pulls/9"), self.paths())

    def test_which_updates_go_alone(self):
        merged = self.combined(7, 8, merged_at="2026-01-01T00:00:00Z")
        closed = [self.combined(3, 4), self.combined(5), merged]
        self.answers["pulls?state=closed"] = closed
        self.assertEqual(batch.alone(), {3, 4})


if __name__ == "__main__":
    unittest.main()
