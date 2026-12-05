# 2026-12-04 · `kix/lib/helm.nix` · The `extraFlags` check refuses a flag's value that looks like a flag Kix owns.

`checkExtraFlags` reads every element of `extraFlags` as a flag, so `[ "--set" "-n=3" ]` fails with [K5336] although `-n=3` is the value of `--set`. Telling values from flags needs a table of which `helm template` flags take a value. The workaround is the one-word form, such as `"--set=-n=3"`.
