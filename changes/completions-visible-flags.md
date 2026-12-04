+++
kind = "fixed"
+++
`kix completions` no longer offers global flags such as `--context` and `--flake` after commands that ignore them, and it exits without an error when the reader closes the pipe early, as in `kix completions bash | head`.
