+++
kind = "fixed"
+++
Shell completion scripts from `kix completions` now suggest only the global flags each subcommand uses, leaving out ignored flags such as `--context` and `--flake`. `kix completions` also exits cleanly when its output pipe closes early, as in `kix completions bash | head`, where it previously panicked.
