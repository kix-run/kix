+++
kind = "added"
cli = ["kix deploy"]
+++
When you decline the confirmation prompt, `kix deploy --log-format json` now writes a final `summary` line with `"declined": true`. Scripts reading stdout can distinguish a declined prompt from a run that exited before writing a summary.
