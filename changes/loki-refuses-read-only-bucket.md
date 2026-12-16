+++
kind = "error"
packages = ["experimental/loki"]
id = "K4119"
permanent = true
+++
Before upgrading, if a `loki` instance uses a `garage-bucket` instance with `permissions.read = false` or `permissions.write = false`, connect `deps.s3Bucket` to the `garage-bucket` instance that has read and write access to the bucket, or set both `permissions.read` and `permissions.write` to `true`. Kix now stops the build with `[K4119]` when a `loki` instance's `s3Bucket` dependency sets `out.permissions.read` or `out.permissions.write` to `false`. Loki reads, writes, and deletes log chunks and index files in the bucket, so keys without both permissions already failed at runtime. Buckets with read and write access and `kix.mkImport` buckets that omit `out.permissions` are unaffected.
