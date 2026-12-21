+++
kind = "fixed"
packages = ["experimental/loki"]
+++
With `deps.s3Bucket`, the build now refuses an `image.tag` on `loki` that names a Loki release before 3.7.0. Those releases do not know `compactor.deletion_marker_object_store_prefix`, which the package sets with a bucket, and exited at start. Set `image.tag` to 3.7.0 or later. A tag that names no version is not checked.
