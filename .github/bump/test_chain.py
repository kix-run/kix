"""Tests for chain.py. They ask nothing of GitHub.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import datetime
import os
import unittest

os.environ.setdefault("GH_TOKEN", "unused")
os.environ.setdefault("GITHUB_REPOSITORY", "kix-run/kix")

import chain  # noqa: E402 - batch reads the environment when it is imported

NOON = datetime.datetime(2026, 12, 29, 12, 0, tzinfo=datetime.UTC)


def ago(**amount):
    return NOON - datetime.timedelta(**amount)


def step(**state):
    """Return the step for a day whose Bump detect ran an hour ago."""
    state = {"detected": ago(hours=1), "nightly": ago(days=1)} | state
    return chain.next_step(chain.State(now=NOON, **state))[0]


class NextStepTest(unittest.TestCase):
    def test_the_day_in_order(self):
        self.assertEqual(step(detecting=True), "wait")
        self.assertEqual(step(agents=2), "wait")
        self.assertEqual(step(checking=[7]), "wait")
        self.assertEqual(step(ready=[7]), "batch")
        self.assertEqual(step(ready=[7], batching=True), "wait")
        combined = {"combined_since": ago(minutes=20), "combined_has": [7]}
        self.assertEqual(step(ready=[7], combined="waiting", **combined), "wait")
        self.assertEqual(step(merged=ago(minutes=1)), "nightly")
        self.assertEqual(step(merged=ago(minutes=9), nightly=ago(minutes=5)), "done")

    def test_a_day_without_updates_still_publishes(self):
        self.assertEqual(step(), "nightly")

    def test_ready_updates_wait_for_the_others_but_not_for_ever(self):
        self.assertEqual(step(ready=[7], agents=1), "wait")
        self.assertEqual(step(ready=[7], agents=1, detected=ago(hours=4)), "batch")
        self.assertEqual(step(ready=[7], checking=[8], detected=ago(hours=4)), "batch")

    def test_a_stuck_agent_does_not_stop_the_nightly(self):
        self.assertEqual(step(agents=1, detected=ago(hours=4)), "nightly")

    def test_a_stuck_combined_pull_request_does_not_stop_the_nightly(self):
        stuck = {"combined": "waiting", "combined_has": [7], "ready": [7]}
        self.assertEqual(step(combined_since=ago(hours=4), **stuck), "nightly")
        self.assertEqual(step(combined="stopped", ready=[7, 8]), "nightly")

    def test_a_batch_that_cannot_be_built_is_not_started_for_ever(self):
        self.assertEqual(step(ready=[7], failed_batches=1), "batch")
        self.assertEqual(step(ready=[7], failed_batches=2), "nightly")

    def test_an_update_that_comes_late_gets_its_own_nightly(self):
        day = {"detected": ago(hours=6), "nightly": ago(hours=2)}
        self.assertEqual(step(ready=[8], **day), "batch")
        self.assertEqual(step(merged=ago(minutes=1), **day), "nightly")
        self.assertEqual(step(**day), "done")

    def test_a_nightly_that_is_being_built_is_not_replaced(self):
        self.assertEqual(step(merged=ago(minutes=1), publishing=True), "wait")

    def test_nothing_happens_before_the_first_run(self):
        self.assertEqual(step(detected=None, nightly=None), "done")


def run(title, conclusion, **more):
    return {
        "id": 1,
        "display_title": title,
        "status": "completed",
        "conclusion": conclusion,
        "created_at": ago(hours=1).isoformat(),
        "html_url": "https://example.test/1",
    } | more


class ProblemsTest(unittest.TestCase):
    def found(self, detects=(), agents=(), nightlies=(), reason=None, **state):
        return chain.problems(
            chain.State(now=NOON, **state),
            detects,
            agents,
            nightlies,
            reason=lambda _: reason,
        )

    def test_a_good_day_has_none(self):
        good = [run("Bump n8n to 3.7.6", "success")]
        self.assertEqual(self.found([run("Bump detect", "success")], good, good), [])

    def test_a_refusal_is_listed_at_once(self):
        [line] = self.found(
            agents=[run("Bump n8n to 3.7.6", "failure")], reason="refused"
        )
        self.assertIn("refused", line)

    def test_a_version_an_agent_decided_against_is_listed(self):
        [line] = self.found(
            agents=[run("Bump n8n to 3.7.6", "failure")], reason="stays"
        )
        self.assertIn("decided against", line)

    def test_a_failure_is_listed_after_the_last_try(self):
        self.assertEqual(self.found(agents=[run("Bump n8n to 3.7.6", "failure")]), [])
        last = run("Bump n8n to 3.7.6 (try 3)", "failure")
        [line] = self.found(agents=[last])
        self.assertIn("3 tries", line)
        old = last | {"created_at": ago(days=31).isoformat()}
        self.assertEqual(self.found(agents=[old]), [])

    def test_only_the_newest_run_of_a_package_counts(self):
        runs = [
            run("Bump n8n to 3.7.7", "success"),
            run("Bump n8n to 3.7.6 (try 3)", "failure"),
        ]
        self.assertEqual(self.found(agents=runs), [])

    def test_a_run_that_has_not_ended_is_no_problem(self):
        going = run("Bump detect", None, status="in_progress")
        self.assertEqual(self.found([going], nightlies=[going]), [])

    def test_the_other_workflows(self):
        bad = [run("Bump detect", "failure")]
        found = self.found(bad, nightlies=bad, combined="stopped", failed_batches=2)
        self.assertEqual(len(found), 4)


class DroppedTest(unittest.TestCase):
    def lines(self, agents=(), closed=NOON, label=chain.batch.FAILED):
        pr = {
            "number": 5,
            "body": "<!-- bump-target: n8n 3.7.6 -->",
            "labels": [{"name": label}],
            "closed_at": closed.isoformat(),
        }
        return len(chain.dropped(chain.State(now=NOON), [pr], agents))

    def test_until_a_newer_version_is_tried(self):
        self.assertEqual(self.lines(), 1)
        self.assertEqual(self.lines([run("Bump n8n to 3.7.6", "success")]), 1)
        self.assertEqual(self.lines([run("Bump n8n to 3.7.7", "success")]), 0)
        self.assertEqual(self.lines(closed=ago(days=31)), 0)
        self.assertEqual(self.lines(label="other"), 0)


class ReportTest(unittest.TestCase):
    def setUp(self):
        self.calls, self.issues = [], []

        def api(method, path, body=None):
            if method == "GET":
                return self.issues
            self.calls.append((method, path, body))

        self.api, chain.batch.api = chain.batch.api, api
        self.addCleanup(setattr, chain.batch, "api", self.api)

    def test_the_issue_opens_changes_and_closes(self):
        chain.report([])
        self.assertEqual(self.calls, [])
        chain.report(["one"])
        [(method, path, new)] = self.calls
        self.assertEqual((method, path), ("POST", "issues"))
        self.issues = [{"number": 5, "title": chain.ISSUE, "body": new["body"]}]
        self.calls.clear()
        chain.report(["one"])
        self.assertEqual(self.calls, [])
        chain.report(["one", "two"])
        self.assertEqual([c[1] for c in self.calls], ["issues/5", "issues/5/comments"])
        self.assertNotIn("one", self.calls[1][2]["body"].split("list:")[1])
        self.calls.clear()
        chain.report([])
        self.assertEqual(self.calls[-1], ("PATCH", "issues/5", {"state": "closed"}))


if __name__ == "__main__":
    unittest.main()
