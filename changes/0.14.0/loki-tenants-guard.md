+++
kind = "changed"
packages = ["experimental/loki"]
+++
With `deps.s3Bucket`, the `bucket-guard` init container of `loki` now records `tenants.enabled` on the PersistentVolumeClaim and refuses to start Loki after the setting changes, because Loki then reads other tenants and the logs stored so far no longer show up. The pod stays in `Init:Error`, and then `Init:CrashLoopBackOff` as Kubernetes retries it, and the container's log names the setting to restore, and the file to delete to make the change anyway. A claim with no record yet records the setting it starts with.
