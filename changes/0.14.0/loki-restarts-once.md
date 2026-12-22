+++
kind = "note"
packages = ["experimental/loki"]
+++
No configuration changes are required. On the first deploy after upgrading, any `loki` instance with `deps.s3Bucket` restarts once because the `bucket-guard` init container script was updated to reject a PersistentVolumeClaim that holds filesystem logs when `settings.schema_config.configs` has no `filesystem` period. Any `loki` instance with `healthCheck.enabled = true` also re-runs its health-check Job once because the probe script was updated to send an `X-Scope-OrgID` header when `tenants.enabled` is `true`.
