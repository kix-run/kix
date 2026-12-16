+++
kind = "added"
packages = ["experimental/garage-bucket"]
library = ["kix.contracts.experimental.s3Bucket"]
+++
Package authors can read a bucket's expiry and its key's rights from two new optional `s3Bucket` contract fields. `expireAfterDays` is `null` when the store keeps objects until a client deletes them, or the number of days after which it deletes every object. `permissions` is `{ read; write; owner; }`: whether the key may read objects, write and delete them, and change the bucket's settings. A provider that does not know a field leaves it out, and a consumer treats that as unknown. `garage-bucket` publishes `permissions` always, and `expireAfterDays` from `lifecycle.expireAfterDays` except on a read-only instance, which cannot see the rule the writing instance sets. A `kix.mkImport` may set either field to let consumers check the bucket. A contract field may now be marked `providerMayOmit = true` for such a fact.
