+++
kind = "note"
packages = ["experimental/loki"]
+++
A `loki` instance with `healthCheck.enabled` runs its health check once more on the first deploy after the upgrade, because the check's script changed to send a tenant when tenants are on.
