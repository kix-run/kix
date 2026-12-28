#!/usr/bin/env bash
# Run one agent, and exit with its status.
#
# usage: run-agent.sh <model> <minutes> <brief> <transcript>
#
# The agent signs in to the Claude API with the job's GitHub identity, so the
# job needs `id-token: write` and the ANTHROPIC_* variables. The transcript is
# one JSON object on each line, and the last one has the cost. The exit status
# is 124 or 137 when the time ran out.
set -uo pipefail

model="$1" minutes="$2" brief="$3" transcript="$4"

# Claude Code refuses to skip its permission prompts as root unless told it is
# in a sandbox, and some runners run jobs as root. The VM is thrown away after
# the job and holds no secrets.
export IS_SANDBOX=1

# The Claude API keeps an agent's context cached for five minutes after its
# last request. After a longer wait, the whole context is written to the cache
# again, which costs about as much as 25 more requests. A command that takes
# longer than four minutes goes on in the background, and the agent looks at
# it again in time. Claude Code stops a command after 10 minutes in the
# background, unless the default timeout is longer.
export CLAUDE_CODE_AUTO_BACKGROUND_TIMEOUT_MS=240000
export BASH_DEFAULT_TIMEOUT_MS=3600000

# Each GitHub identity token lasts about five minutes, and the Claude API
# accepts each one only once, because it refuses a repeated `jti` as a replay.
# Claude Code rereads this file whenever it exchanges it for a new Claude API
# token, so keep a fresh one in it for the whole run.
export ANTHROPIC_IDENTITY_TOKEN_FILE="$RUNNER_TEMP/gha-jwt"
# Write the file only when the request returned a token, so that a failed
# request leaves the previous token in place.
fetch() {
  local token
  token=$(curl -sSf -H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=https://api.anthropic.com" \
    | jq -er .value) || return 1
  printf '%s' "$token" > "$ANTHROPIC_IDENTITY_TOKEN_FILE.new" \
    && mv "$ANTHROPIC_IDENTITY_TOKEN_FILE.new" "$ANTHROPIC_IDENTITY_TOKEN_FILE"
}
fetch || exit 1
( while sleep 120; do fetch || true; done ) &
refresher=$!
trap 'kill "$refresher"' EXIT

# Only the loop above needs the variables that request a token, so the agent
# starts without them.
timeout --kill-after=60 "${minutes}m" \
  env -u ACTIONS_ID_TOKEN_REQUEST_TOKEN -u ACTIONS_ID_TOKEN_REQUEST_URL \
  claude -p --model "$model" --dangerously-skip-permissions \
    --output-format stream-json --verbose < "$brief" > "$transcript"
status=$?
echo "Claude Code exited with $status"
tail -n1 "$transcript" | jq -r '
  (.total_cost_usd | if type == "number" then . * 100 | round / 100 | "$\(.)" else "unknown" end) as $cost
  | "cost: \($cost), turns: \(.num_turns // "unknown")"' || true
exit "$status"
