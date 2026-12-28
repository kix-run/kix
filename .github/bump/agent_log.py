#!/usr/bin/env python3
"""Describe one agent's log, and refuse to publish a file that holds a credential.

Usage: agent_log.py row <role> <outcome> <start-file> <transcript>
       agent_log.py total <transcript>...
       agent_log.py check <file-or-folder>...

`row` prints one line of a Markdown table: the role, the outcome, the turns,
the minutes, the cost, and the model. It works on the log of an agent that
was stopped too, which has no final result, and then says that the cost is
unknown. `<start-file>` holds the time the agent started, in seconds.

`total` prints what the agents cost together, such as `$6.93`. A log that
names no cost adds "or more", because Claude Code writes the cost last.

`check` looks for the credentials that exist on the machine the agent runs
on. Anyone with a GitHub account can download an artifact of a public
repository, and GitHub hides secrets only in the run's own output, not in
files. It prints the name of each file with a match and the kind of
credential, never the match. The exit status is 1 when it found one.
"""

import base64
import json
import os
import re
import sys
from pathlib import Path

SHAPES = {
    "a Claude API credential": re.compile(r"sk-ant-[A-Za-z0-9_-]{20,}"),
    "an OpenRouter key": re.compile(r"\bsk-or-v1-[A-Za-z0-9]{32,}"),
    "a GitHub token": re.compile(
        r"\bgh[pousr]_[A-Za-z0-9_]{30,}|\bgithub_pat_[A-Za-z0-9_]{40,}"
    ),
}
JWT = re.compile(r"eyJ[A-Za-z0-9_-]{10,}\.(eyJ[A-Za-z0-9_-]{10,})\.[A-Za-z0-9_-]{10,}")
# The host in the issuer of the identity tokens GitHub gives a job. A
# test cluster and the software in it make tokens of their own, which are
# worth nothing once the machine is gone.
GITHUB_ISSUER = "actions.githubusercontent.com"
# With this value a process in the job can ask GitHub for identity tokens.
REQUEST_TOKEN = "ACTIONS_ID_TOKEN_REQUEST_TOKEN"


def issuer(payload):
    """Return the issuer named in the payload of a JSON web token, or None."""
    try:
        claims = json.loads(
            base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4))
        )
    except ValueError:
        return None
    return str(claims.get("iss")) if isinstance(claims, dict) else None


def credentials(text, request_token=""):
    """Return the kinds of credential that `text` holds."""
    found = {kind for kind, shape in SHAPES.items() if shape.search(text)}
    if any(GITHUB_ISSUER in (issuer(p) or "") for p in JWT.findall(text)):
        found.add("a GitHub identity token")
    if request_token and request_token in text:
        found.add("the token that requests GitHub identity tokens")
    return sorted(found)


def check(paths):
    found = False
    for path in paths:
        files = sorted(path.rglob("*")) if path.is_dir() else [path]
        for file in files:
            if not file.is_file():
                continue
            text = file.read_text(errors="replace")
            for kind in credentials(text, os.environ.get(REQUEST_TOKEN, "")):
                print(f"{file.name} holds {kind}")
                found = True
    return 1 if found else 0


def row(role, outcome, start, end, transcript):
    """Return the table row for one agent."""
    model, turns, result = "unknown", set(), {}
    for line in transcript.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            # The last line of an agent that was killed can be cut short.
            continue
        if not isinstance(event, dict):
            continue
        if event.get("type") == "system" and event.get("model"):
            model = event["model"]
        elif event.get("type") == "assistant":
            turns.add((event.get("message") or {}).get("id"))
        elif event.get("type") == "result":
            result = event
    cost = result.get("total_cost_usd")
    cells = [
        role,
        outcome,
        str(result.get("num_turns") or len(turns)),
        str(round((end - start) / 60)),
        f"${cost:.2f}" if isinstance(cost, (int, float)) else "unknown",
        model,
    ]
    return "| " + " | ".join(cells) + " |"


def total(transcripts):
    """Return the cost of all agents together."""
    costs = []
    for transcript in transcripts:
        try:
            last = json.loads(transcript.strip().splitlines()[-1])
            costs.append(float(last["total_cost_usd"]))
        except (IndexError, KeyError, TypeError, ValueError):
            costs.append(None)
    known = sum(c for c in costs if c is not None)
    return f"${known:.2f}" + (" or more" if None in costs else "")


def main():
    args = sys.argv[1:]
    if args[:1] == ["total"] and len(args) > 1:
        print(total(Path(a).read_text(errors="replace") for a in args[1:]))
        return 0
    if args[:1] == ["check"] and len(args) > 1:
        return check([Path(a) for a in args[1:]])
    if args[:1] == ["row"] and len(args) == 5:
        role, outcome, start, transcript = args[1:]
        file = Path(transcript)
        print(
            row(
                role,
                outcome,
                int(Path(start).read_text()),
                file.stat().st_mtime,
                file.read_text(errors="replace"),
            )
        )
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
