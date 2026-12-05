+++
kind = "fixed"
+++
Completion scripts from `kix completions` now suggest only commands and flags shown in `--help`. They no longer offer removed commands and flags, or global flags that a subcommand ignores (such as `--context` and `--flake`). `kix completions` also exits cleanly instead of panicking when its output pipe closes early, such as in `kix completions bash | head`.
