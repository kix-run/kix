+++
kind = "added"
+++
`kix self upgrade` now accepts `--dry-run` to preview an upgrade without downloading or installing the new release, moving the `kix` symlink, or rewriting the install receipt (it still downloads and verifies the signed release index and may keep a verified copy on disk). When a newer release is available, Kix prints the version it would install and the `kix` symlink it would update (such as `~/.local/bin/kix`).
