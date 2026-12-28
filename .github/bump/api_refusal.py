#!/usr/bin/env python3
"""Print the Claude API's message when the API refused to serve an agent.

Usage: api_refusal.py <transcript.jsonl>

The transcript is what `claude -p --output-format stream-json` writes. The
script prints the message on one line when the agent stopped because the API
would not serve it, for a reason that has nothing to do with the package:
a usage limit, billing, sign-in, or an outage. It prints nothing when the
agent finished, failed, or was killed.

It reads the transcript's last line. Claude Code writes a `result` there
with `is_error`, `terminal_reason` ("api_error" when a request to the API
ended the run), `api_error_status` (the HTTP status), and `result` (the
message).
"""

import json
import re
import sys
from pathlib import Path

# Sign-in, billing, permission, unknown model, and rate limit or spend cap.
# Every status from 500 up is an outage or an overload.
# https://platform.claude.com/docs/en/api/errors
REFUSED = {401, 402, 403, 404, 429}
# A spend limit the owner set returns status 400 and `invalid_request_error`,
# as a malformed request does, and has no error code. Only the message tells
# them apart, and the API documents how it starts.
# https://platform.claude.com/docs/en/api/rate-limits#setting-your-own-spend-limit
SPEND_LIMIT = re.compile(
    r"You have reached your specified (workspace )?API usage limits"
)

# Claude Code signs in by exchanging the job's GitHub identity token. When
# that fails, it leaves `api_error_status` empty and names the status only in
# the message.
SIGN_IN = "API Error: Token exchange failed"


def refusal(transcript):
    """Return the API's message, or None when the API did not refuse the agent."""
    lines = transcript.strip().splitlines()
    try:
        last = json.loads(lines[-1])
    except (IndexError, ValueError):
        # Claude Code was killed before it wrote its result.
        return None
    if not isinstance(last, dict) or last.get("type") != "result":
        return None
    if not last.get("is_error") or last.get("terminal_reason") != "api_error":
        return None
    # The message goes into a step output, which ends at a line break.
    message = " ".join(str(last.get("result") or "").split())
    if message.startswith(SIGN_IN):
        return message.removeprefix("API Error: ")[:500]
    status = last.get("api_error_status")
    if not isinstance(status, int):
        return None
    message = message.removeprefix(f"API Error: {status} ")
    if (
        status in REFUSED
        or status >= 500
        or (status == 400 and SPEND_LIMIT.match(message))
    ):
        return message[:500] or f"HTTP status {status}"
    return None


def main():
    path = Path(sys.argv[1])
    message = refusal(path.read_text(errors="replace")) if path.exists() else None
    if message:
        print(message)


if __name__ == "__main__":
    main()
