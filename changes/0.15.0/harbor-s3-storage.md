+++
kind = "added"
packages = ["harbor"]
+++
Harbor can store image layers in an S3 bucket. Connect `deps.s3Bucket` to a `garage-bucket`, a `ceph-object-bucket`, or a `kix.mkImport` for a bucket elsewhere, and leave out the `storage` claim. Several registry pods can then share the bucket: `registry.replicas` defaults to 2 above availability `none`. Pulls go through Harbor. To send clients straight to the bucket, set `registry.settings.storage.redirect.disable = false`, but only when every client that pulls can reach the bucket's address. The build refuses a bucket that deletes objects by age, a key that cannot read or write the bucket, and a bucket beside the `storage` claim, because Kix does not move images from the claim to a bucket. Pointing `s3Bucket` at another bucket later is not supported either: the images in the old bucket no longer pull. Harbor with a `storage` claim renders as before.
