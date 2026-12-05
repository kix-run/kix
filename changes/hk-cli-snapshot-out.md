+++
kind = "fixed"
cli = ["kix snapshot --out"]
+++
`kix snapshot` no longer deletes a directory that holds anything a snapshot does not write. Before, `--out` replaced any existing directory, so `kix snapshot prod --out .` deleted the files in the current folder. It now refuses before it reads the cluster, unless the directory is empty or holds only an earlier snapshot. `--out` is now optional and defaults to `<CLUSTER>-snapshot`.
