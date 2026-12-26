+++
kind = "note"
packages = ["experimental/snapshot-controller"]
library = ["kix.flavors.rke2"]
+++
`kix deploy` now waits until the storage system has finished a `VolumeSnapshot` (`status.readyToUse` is `true`), and `kix status` reports the snapshot as ready only then. Before, the deploy went on as soon as the object existed, even when the snapshot then failed. The first deploy of a snapshot of a large volume can need a longer `--timeout`: a snapshot of a 2 GiB volume took more than one minute on AWS, so start with `--timeout 15m` for a volume of tens of gigabytes. If the deploy times out, run it again. The storage system keeps working on the snapshot in the meantime. This applies to snapshots built from the `snapshot-controller` package and on the `rke2` flavor.
