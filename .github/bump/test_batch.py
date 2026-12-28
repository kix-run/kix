"""Tests for batch.py. They ask GitHub nothing.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import os
import unittest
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


class FailedTest(unittest.TestCase):
    """A stand-in for GitHub that answers from `self.answers` and keeps the rest."""

    def setUp(self):
        self.sent, self.answers = [], {}

        def api(method, path, body=None):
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

    def test_failed_checks_run_a_second_time_and_not_a_third(self):
        done = {"status": "completed", "conclusion": "failure"}
        first = workflow(10, 1, 7, run_attempt=1, **done)
        good = workflow(11, 2, 8, run_attempt=1, **done | {"conclusion": "success"})
        self.answers["actions/runs"] = {"workflow_runs": [first, good]}
        self.assertTrue(batch.rerun_failed("abc"))
        self.assertEqual(self.paths(), [("POST", "actions/runs/10/rerun-failed-jobs")])
        self.answers["actions/runs"] = {"workflow_runs": [first | {"run_attempt": 2}]}
        self.assertFalse(batch.rerun_failed("abc"))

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
