"""Tests for api_refusal.py, and for how detect.py treats a refused run.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import json
import unittest
from pathlib import Path

import detect
from api_refusal import refusal

# The result lines of real runs, with only the fields that say how the run
# ended. LIMIT is from 21 Dec 2026, when the workspace reached its limit.
LIMIT = {
    "type": "result",
    "subtype": "success",
    "is_error": True,
    "terminal_reason": "api_error",
    "api_error_status": 400,
    "result": "API Error: 400 You have reached your specified workspace API usage"
    " limits. You will regain access on 2027-01-01 at 00:00 UTC.",
}
FINISHED = {
    "type": "result",
    "subtype": "success",
    "is_error": False,
    "terminal_reason": "completed",
    "api_error_status": None,
    "result": "### Outcome\nupgraded",
}


def transcript(result):
    first = {"type": "system", "subtype": "init"}
    return "".join(json.dumps(line) + "\n" for line in (first, result))


def api_error(status, message):
    return transcript(LIMIT | {"api_error_status": status, "result": message})


class RefusalTest(unittest.TestCase):
    def test_the_workspace_limit_gives_the_api_message(self):
        self.assertEqual(
            refusal(transcript(LIMIT)),
            "You have reached your specified workspace API usage limits."
            " You will regain access on 2027-01-01 at 00:00 UTC.",
        )

    def test_the_organization_limit_is_a_refusal(self):
        message = "You have reached your specified API usage limits."
        self.assertEqual(refusal(api_error(400, f"API Error: 400 {message}")), message)

    def test_a_status_that_is_not_about_the_request_is_a_refusal(self):
        for status in (401, 402, 403, 404, 429, 500, 503, 529):
            with self.subTest(status=status):
                self.assertEqual(
                    refusal(api_error(status, f"API Error: {status} No")), "No"
                )

    def test_a_request_the_api_finds_invalid_is_a_failure(self):
        for status in (400, 413, 422):
            with self.subTest(status=status):
                self.assertIsNone(
                    refusal(api_error(status, f"API Error: {status} messages: invalid"))
                )

    def test_a_success_is_no_refusal(self):
        self.assertIsNone(refusal(transcript(FINISHED)))

    def test_an_agent_that_quotes_the_limit_is_no_refusal(self):
        self.assertIsNone(refusal(transcript(FINISHED | {"result": LIMIT["result"]})))

    def test_an_agent_that_failed_is_no_refusal(self):
        for reason in ("prompt_too_long", "max_turns", "model_error"):
            with self.subTest(reason=reason):
                ended = {"is_error": True, "terminal_reason": reason}
                self.assertIsNone(refusal(transcript(FINISHED | ended)))

    def test_a_killed_agent_is_no_refusal(self):
        for text in ("", '{"type": "system"}\n', '{"type": "resu'):
            with self.subTest(text=text):
                self.assertIsNone(refusal(text))

    def test_an_error_without_a_status_is_no_refusal(self):
        self.assertIsNone(refusal(api_error(None, "API Error: Connection error.")))

    def test_a_failed_sign_in_has_no_status_and_is_a_refusal(self):
        message = (
            "Token exchange failed with status 401 (request-id req_1):"
            ' {"error":{"type":"authentication_error"}}'
        )
        self.assertEqual(refusal(api_error(None, f"API Error: {message}")), message)

    def test_the_message_is_one_line(self):
        self.assertEqual(
            refusal(api_error(529, "API Error: 529 Over\nloaded\r\n::error::x")),
            "Over loaded ::error::x",
        )


class NextTryTest(unittest.TestCase):
    def next(self, *runs, refused=()):
        return detect.next_try(list(runs), refused=lambda run: run in refused)

    def test_no_run_or_a_success_starts_at_the_first_try(self):
        self.assertEqual(self.next(), (1, None))
        self.assertEqual(self.next(("success", 1, 1)), (1, None))

    def test_a_refused_run_does_not_count(self):
        self.assertEqual(self.next(("failure", 1, 1), refused={1}), (1, None))
        self.assertEqual(self.next(("failure", 2, 3), refused={2}), (3, None))

    def test_a_failed_run_is_followed_by_the_next_try(self):
        self.assertEqual(self.next(("failure", 1, 1)), (2, None))
        runs = ("timed_out", 2, 2), ("failure", 1, 1)
        self.assertEqual(self.next(*runs), (3, None))

    def test_the_last_try_is_the_end_for_this_version(self):
        number, why = self.next(("failure", 3, 3), ("failure", 2, 2))
        self.assertIsNone(number)
        self.assertIn("next release", why)

    def test_the_newest_failed_run_decides(self):
        runs = ("failure", 2, 2), ("failure", 1, 1)
        self.assertEqual(self.next(*runs, refused={2}), (2, None))
        self.assertEqual(self.next(*runs, refused={1}), (3, None))

    def test_a_cancelled_run_does_not_hide_a_failed_one(self):
        self.assertEqual(self.next(("cancelled", 2, 2), ("failure", 1, 1)), (2, None))

    def test_a_running_run_holds_the_next_one_back(self):
        number, why = self.next(("queued", 2, 2), ("failure", 1, 1))
        self.assertIsNone(number)
        self.assertIn("running", why)

    def test_the_title_of_a_run_gives_its_target_and_try(self):
        def read(title):
            m = detect.TITLE.match(title)
            return m and (m[1], m[2], m[3])

        self.assertEqual(read("Bump n8n to 3.7.6"), ("n8n", "3.7.6", None))
        self.assertEqual(read("Bump n8n to 3.7.6 (try 2)"), ("n8n", "3.7.6", "2"))
        self.assertIsNone(read("Bump detect"))


class RefusedStepTest(unittest.TestCase):
    def refused(self, *steps):
        jobs = [{"steps": [{"name": n, "conclusion": c} for n, c in steps]}, {}]
        original = detect.pages
        detect.pages = lambda path: iter(jobs)
        self.addCleanup(setattr, detect, "pages", original)
        return detect.api_refused(1)

    def test_the_step_failed(self):
        self.assertTrue(
            self.refused(("Run the agent", "failure"), (detect.REFUSED_STEP, "failure"))
        )

    def test_the_step_was_skipped(self):
        self.assertFalse(
            self.refused(("Run the agent", "failure"), (detect.REFUSED_STEP, "skipped"))
        )

    def test_a_run_from_before_the_step_existed(self):
        self.assertFalse(self.refused(("Run the agent", "failure")))

    def test_the_workflow_has_the_step(self):
        workflow = Path(__file__).parents[1] / "workflows" / detect.WORKFLOW
        self.assertIn(f"      - name: {detect.REFUSED_STEP}\n", workflow.read_text())

    def test_the_workflow_counts_the_same_tries(self):
        workflow = Path(__file__).parents[1] / "workflows" / detect.WORKFLOW
        self.assertIn(f"fromJSON(inputs.try) < {detect.TRIES}\n", workflow.read_text())


if __name__ == "__main__":
    unittest.main()
