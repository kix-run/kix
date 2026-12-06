+++
kind = "fixed"
cli = ["kix snapshot --out"]
+++
`kix snapshot` now replaces an existing output directory only when it is empty or contains only subdirectories, `.yaml` files, and top-level `README.md` or `kix-snapshot.json`, with no symlinks. Otherwise, Kix stops with an error and leaves the directory unchanged. Previously, `kix snapshot` deleted any existing `--out` directory, so `kix snapshot prod --out .` deleted the contents of the current directory. `--out` is now optional on `kix snapshot` and defaults to `<CLUSTER>-snapshot`. In `kix plan --help` and `kix deploy --help`, `--offline` now explains that `kix deploy --offline` connects to the cluster after you confirm and re-plans before applying (previously, the help text said `--offline` never contacted the cluster).
