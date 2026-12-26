# 2026-12-25 · `cli/kix-core/src/eval/helm.rs` · Helm cannot read a project file passed with `--set-file` in `extraFlags`.

With the default builder, `extraFlags = [ "--set-file" "a=${./b.txt}" ]` fails
with "open /nix/store/<hash>-b.txt: no such file or directory". The file
is in Kix's local store, under `~/.cache/kix/store`, and Kix passes Helm
the path without that folder.
