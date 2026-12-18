+++
kind = "changed"
packages = ["experimental/loki"]
+++
`loki` can read a bucket that another Loki wrote. With an `s3Bucket` dependency and no filesystem schema period, the periods before `bucketFrom` may be TSDB periods in the bucket, and only filesystem periods must keep the index prefix `index_` and the 24h index period. The `bucket-guard` init container then refuses a claim that already holds filesystem logs. To take over a bucket, restate its schema periods in `settings.schema_config.configs`, set `bucketFrom` to the start of the first one, match its `tenants.enabled`, and start with `retention.period = "0s"`.
