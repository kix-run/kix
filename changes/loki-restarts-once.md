+++
kind = "note"
packages = ["experimental/loki"]
+++
The first deploy after the upgrade restarts each `loki` instance that has an `s3Bucket` dependency once, because its `bucket-guard` init container's script changed. The script now also refuses a claim that holds filesystem logs when the schema has no filesystem period. An instance with `healthCheck.enabled` runs its health check once more, because the check's script changed to send a tenant when tenants are on.
