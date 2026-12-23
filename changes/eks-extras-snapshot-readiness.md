+++
kind = "fixed"
packages = ["experimental/snapshot-controller"]
+++
`kix deploy` and `kix status` report a `VolumeSnapshot` as ready only once the storage system has finished the snapshot (`status.readyToUse` is `true`). Before, the deploy went on as soon as the object existed, so it could finish while the snapshot was still being taken or had failed. This applies to snapshots built from the `snapshot-controller` package and on the `rke2` flavor. A snapshot that takes longer than the readiness timeout now needs a longer `--timeout` (up to 5 minutes).
