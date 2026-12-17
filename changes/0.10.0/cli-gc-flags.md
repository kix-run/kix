+++
kind = "error"
cli = ["kix gc --hard", "kix gc --include-unstamped", "kix gc --include-unattributed", "kix gc --include-copies"]
id = "K9205"
remove-in = "0.11"
removed = true
+++
Replace `kix gc --hard` with `kix gc --full-scan`, and replace `--include-unattributed` and `--include-copies` with `--include`, which requires `--full-scan` and takes a comma-separated list (such as `--include unattributed,copies`). Remove `--include-unstamped`, or replace it with `--include unattributed` (`--full-scan` already checks objects belonging to the cluster). Passing any of the old flags stops with `[K9205]` and names the replacement.
