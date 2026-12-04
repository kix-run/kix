+++
kind = "added"
+++
`kix deploy --log-format json` now ends with a `summary` line that has `"declined": true` when you decline the confirmation prompt, so a program reading the log can tell a declined deploy from one that stopped before it printed anything.
