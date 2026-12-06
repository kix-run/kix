# 2026-12-06 · `scripts/copy-pass` · The script exits 3, an undocumented code, when Antigravity refuses the request for quota.

`agy` printed `RESOURCE_EXHAUSTED (code 429): Individual quota reached ... Resets in 1h5m` and exited 3. `set -euo pipefail` makes copy-pass exit with that code before its own check runs, so the caller sees neither exit 1 ("Antigravity did not finish") nor any message from copy-pass. The header lists only 0, 1, and 2, and the quota message is easy to mistake for a flaky API.
