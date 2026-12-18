+++
kind = "error"
packages = ["experimental/loki"]
id = "K5155"
permanent = true
+++
With an `s3Bucket` dependency, set `store = "tsdb"` on every schema period in the bucket. The build now stops with `[K5155]` when a bucket period in `settings.schema_config.configs` uses another store, such as `boltdb-shipper`, because Loki 4.0 removes the BoltDB shipper. Before, only the periods' `object_store` was checked.
