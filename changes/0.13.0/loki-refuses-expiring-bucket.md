+++
kind = "error"
packages = ["experimental/loki"]
id = "K1846"
permanent = true
+++
If a `loki` instance's `s3Bucket` is a `garage-bucket` instance with `lifecycle.expireAfterDays` set, remove that expiry, or connect `loki` to a separate bucket without one, before you upgrade. The build now stops with `[K1846]` for a bucket whose provider reports an expiry. Such a rule deletes every object after that many days, including Loki's index files and its cluster seed, so older logs can no longer be read. To expire old logs, set `retention.period` or `retention.streams` on the `loki` instance instead. Buckets without an expiry, and a `kix.mkImport` that does not set `expireAfterDays`, are not affected.
