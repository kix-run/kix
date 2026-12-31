"""Tests for chain.py. They ask nothing of GitHub.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import datetime
import os
import re
import unittest
from pathlib import Path
from unittest import mock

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


def number(value):
    """Return `value` as GitHub reads it to compare values of two types."""
    return 0 if value in (None, "") else float(value)


def expression(text, inputs):
    """Return what GitHub makes of `text`, for the operators that a title needs."""
    if " || " in text:
        left, right = text.split(" || ", 1)
        return expression(left, inputs) or expression(right, inputs)
    if " && " in text:
        left, right = text.rsplit(" && ", 1)
        return expression(left, inputs) and expression(right, inputs)
    if " == " in text:
        left, right = (expression(t, inputs) for t in text.split(" == "))
        if type(left) is type(right):
            return left == right
        return number(left) == number(right)
    if text.startswith("inputs."):
        return inputs.get(text.removeprefix("inputs."))
    return re.fullmatch(r"'([^']*)'", text)[1]


class TitleTest(unittest.TestCase):
    def title(self, **inputs):
        workflow = Path(__file__).parents[1] / "workflows/bump-detect.yml"
        line = re.search(r"^run-name: (.*)$", workflow.read_text(), re.M)[1]
        return re.sub(
            r"\$\{\{ (.*?) \}\}", lambda m: expression(m[1], inputs) or "", line
        )

    def test_a_missing_input_equals_zero_on_github(self):
        self.assertTrue(expression("inputs.limit == '0'", {}))
        self.assertFalse(expression("inputs.limit == '0'", {"limit": "20"}))

    def test_only_a_run_that_starts_nothing_is_left_out(self):
        self.assertEqual(self.title(limit="0"), chain.LIST_ONLY)
        self.assertEqual(self.title(limit="20"), "Bump detect")
        self.assertEqual(self.title(), "Bump detect", "the daily run has no inputs")


class ProblemsTest(unittest.TestCase):
    def found(
        self, detects=(), agents=(), nightlies=(), weekly=(), reason=None, **state
    ):
        return chain.problems(
            chain.State(now=NOON, **state),
            detects,
            agents,
            nightlies,
            weekly,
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

    def test_a_build_without_a_test_is_listed_while_it_is_due(self):
        runs = [run("Bump stable.app to build-0123456789ab", "failure")]
        [line] = self.found(agents=runs, reason="untested")
        self.assertIn("no test in the repository", line)
        later = NOON + datetime.timedelta(minutes=1)
        self.assertEqual(self.found(agents=runs, reason="untested", detected=later), [])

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
        found = self.found(
            bad, nightlies=bad, weekly=bad, combined="stopped", failed_batches=2
        )
        self.assertEqual(len(found), 5)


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


class TakeApartTest(unittest.TestCase):
    """The update #3 failed all its checks. Only main's own checks differ."""

    def setUp(self):
        self.done, self.pushes = [], []

        def record(name):
            return lambda number, *_, **__: self.done.append((name, number))

        for name in ("drop", "check_afresh"):
            patch = mock.patch.object(chain.batch, name, record(name))
            patch.start()
            self.addCleanup(patch.stop)

        def api(method, path, body=None):
            head = "head_sha" in path
            return {"workflow_runs": [self.update] if head else self.pushes}

        patch = mock.patch.object(chain.batch, "api", api)
        patch.start()
        self.addCleanup(patch.stop)
        self.update = self.run_("failure", ago(hours=5), run_attempt=3)

    def run_(self, conclusion, created, **more):
        return {
            "id": int(created.timestamp()),
            "workflow_id": 7,
            "name": "Library tests",
            "html_url": "url",
            "check_suite_id": 1,
            "status": "completed" if conclusion else "in_progress",
            "conclusion": conclusion,
            "run_attempt": 1,
            "created_at": created.isoformat(),
            "updated_at": created.isoformat(),
        } | more

    def take(self, *pushes):
        self.done.clear()
        self.pushes = list(pushes)
        pr = {"number": 3, "body": "", "head": {"sha": "abc", "ref": "bump/a-1"}}
        changed, broken = chain.take_apart([pr], NOON)
        return changed, len(broken), self.done

    def test_an_update_that_fails_on_a_good_main_is_closed(self):
        good = self.run_("success", ago(hours=6))
        self.assertEqual(self.take(good), (True, 0, [("drop", 3)]))

    def test_nothing_is_closed_while_main_fails(self):
        good, bad = (self.run_(c, ago(hours=6)) for c in ("success", "failure"))
        self.assertEqual(self.take(bad), (False, 1, []))
        self.assertEqual(self.take(self.run_("failure", ago(hours=1)), good)[2], [])

    def test_nothing_is_closed_while_mains_checks_run(self):
        good = self.run_("success", ago(hours=6))
        running = self.run_(None, ago(minutes=5))
        self.assertEqual(self.take(running, good), (False, 0, []))

    def test_an_update_tested_on_a_broken_main_is_tested_afresh(self):
        good = self.run_("success", ago(hours=1))
        running = self.run_(None, ago(hours=1))
        bad = self.run_("failure", ago(hours=6))
        self.assertEqual(self.take(good, bad), (True, 0, [("check_afresh", 3)]))
        self.assertEqual(self.take(running, bad), (False, 0, []))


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
