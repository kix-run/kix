+++
kind = "error"
packages = ["experimental/loki"]
id = "K5155"
permanent = true
+++
On any `loki` instance with `deps.s3Bucket` and custom `settings.schema_config.configs`, set `store = "tsdb"` (and `schema = "v13"`) on every bucket schema period (`object_store = "s3"` or `"aws"`). Kix now fails the build with `[K5155]` when a bucket period uses any other store, such as `boltdb-shipper`, which Loki 4.0 removes. Previously, `loki` checked only `object_store` on custom schema periods.
