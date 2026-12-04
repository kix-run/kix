+++
kind = "fixed"
+++
Shell completion scripts from `kix completions` now leave out everything hidden from `--help`, such as global flags a subcommand ignores (`--context`, `--flake`) and the hidden commands and flags that only refuse removed ones. `kix completions` also exits cleanly when its output pipe closes early, as in `kix completions bash | head`, where it previously panicked.
