+++
kind = "added"
+++
`kix deploy --log-format json` now writes a `summary` line with `"declined": true` when you decline the confirmation prompt. Scripts reading JSON output can now tell a declined deploy from a run that stopped before deploying.
