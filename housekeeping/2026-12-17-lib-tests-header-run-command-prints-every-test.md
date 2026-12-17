# 2026-12-17 · `kix/lib/tests/default.nix` · The run command in the file header prints every test instead of `{ ok = true; ... }`.

The header says `nix eval ... --expr 'import ./kix/lib/tests { }'` prints `{ ok = true; passed = [ ... ]; }` and throws on a failure. The file returns `{ tests; _debug; result; }`, so that command prints all 1985 test values, shows failures inline as `«error»`, and exits 0. Only `(import ./kix/lib/tests { }).result` gives the summary and the throw the header describes.
