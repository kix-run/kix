"""Tests for agent_log.py.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import base64
import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path

import agent_log

INIT = {"type": "system", "subtype": "init", "model": "claude-opus-5-6"}


def log(*events):
    return "\n".join(json.dumps(e) for e in events)


def answer(id):
    return {"type": "assistant", "message": {"id": id}}


def web_token(iss):
    def part(value):
        raw = json.dumps(value).encode()
        return base64.urlsafe_b64encode(raw).decode().rstrip("=")

    return f"{part({'alg': 'RS256'})}.{part({'iss': iss, 'aud': 'x'})}.{'s' * 40}"


class RowTest(unittest.TestCase):
    def test_a_finished_agent(self):
        text = log(
            INIT,
            answer("a"),
            {"type": "result", "num_turns": 41, "total_cost_usd": 1.7},
        )
        self.assertEqual(
            agent_log.row("maker", "upgraded", 1000, 1000 + 54 * 60, text),
            "| maker | upgraded | 41 | 54 | $1.70 | claude-opus-5-6 |",
        )

    def test_an_agent_that_was_stopped_has_no_cost(self):
        # One message arrives as several events, and the last line is cut.
        text = log(INIT, answer("a"), answer("a"), answer("b")) + '\n{"type": "assi'
        self.assertEqual(
            agent_log.row("maker", "cancelled", 0, 600, text),
            "| maker | cancelled | 2 | 10 | unknown | claude-opus-5-6 |",
        )

    def test_the_total_of_two_agents(self):
        maker = '{"type": "system"}\n{"type": "result", "total_cost_usd": 5.569}\n'
        reviewer = '{"type": "result", "total_cost_usd": 1.357}\n'
        self.assertEqual(agent_log.total([maker, reviewer]), "$6.93")
        self.assertEqual(agent_log.total([maker, '{"type": "sys']), "$5.57 or more")
        self.assertEqual(agent_log.total([""]), "$0.00 or more")

    def test_an_empty_log(self):
        self.assertEqual(
            agent_log.row("maker", "invalid", 0, 0, ""),
            "| maker | invalid | 0 | 0 | unknown | unknown |",
        )


class CredentialsTest(unittest.TestCase):
    def test_each_credential_on_the_machine_is_found_inside_json(self):
        github = web_token("https://token.actions.githubusercontent.com")
        for secret, kind in [
            ("sk-ant-oat01-" + "Ab1_" * 10, "a Claude API credential"),
            ("sk-or-v1-" + "a1" * 32, "an OpenRouter key"),
            ("ghs_" + "a1" * 18, "a GitHub token"),
            ("github_pat_" + "a1_" * 20, "a GitHub token"),
            (github, "a GitHub identity token"),
        ]:
            text = json.dumps({"content": f'cat file\n"{secret}"\n'})
            self.assertEqual(agent_log.credentials(text), [kind])

    def test_the_request_token_is_found_by_its_value(self):
        self.assertEqual(
            agent_log.credentials("token=opaque-value;", "opaque-value"),
            ["the token that requests GitHub identity tokens"],
        )
        self.assertEqual(agent_log.credentials("nothing here", ""), [])

    def test_tokens_from_the_test_cluster_are_allowed(self):
        text = web_token("https://kubernetes.default.svc.cluster.local")
        self.assertEqual(agent_log.credentials(text), [])

    def test_names_without_a_value_are_allowed(self):
        text = "echo $ACTIONS_ID_TOKEN_REQUEST_TOKEN sk-ant-... ghs_ gha-jwt eyJ"
        self.assertEqual(agent_log.credentials(text), [])

    def test_check_names_the_file_and_never_prints_the_match(self):
        secret = "sk-ant-oat01-" + "Ab1_" * 10
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "patches").mkdir()
            (Path(d) / "patches" / "0001.patch").write_text(f"+key = {secret}")
            (Path(d) / "report.md").write_text("fine")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(agent_log.check([Path(d)]), 1)
            self.assertEqual(
                out.getvalue(), "0001.patch holds a Claude API credential\n"
            )
            (Path(d) / "patches" / "0001.patch").write_text("+key = null")
            self.assertEqual(agent_log.check([Path(d)]), 0)


if __name__ == "__main__":
    unittest.main()
