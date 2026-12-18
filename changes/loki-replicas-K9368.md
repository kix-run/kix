+++
kind = "error"
packages = ["experimental/loki"]
library = ["kix.modules.experimental.monitoring"]
id = "K9368"
permanent = true
+++
A `loki` instance with `deps.s3Bucket` on a cluster or instance at availability `pod`, `node`, or `zone` now runs three replicas instead of being capped at one, and the build stops with `[K9368]` while it still has a `storage` dependency or a schema period with `object_store = "filesystem"` (the package's own period, kept while `bucketFrom` is after 2024-04-01). To keep one replica as before, set `availability = "none"` on the instance. To move to three replicas: set `storage.size` for the per-pod claims, remove the `storage` instance from the cluster definition (with `kix.modules.experimental.monitoring`, replace `deps.s3Bucket` on the `loki` instance with `monitoring.loki.s3Bucket = "<bucket instance>"`), delete the StatefulSet (`kubectl delete statefulset <name> -n <namespace>`), and deploy. The pod flushes its chunks to the bucket as it stops, and the three new pods start on new claims and read every log from the bucket. Without the delete, Kix replaces the StatefulSet (its `volumeClaimTemplates` cannot change in place), but the new StatefulSet cannot add the new claim to the running old pod, and the deploy fails until that pod is deleted. Kix leaves the old claim on the cluster; delete it with `kix gc` once the pods run. An instance whose filesystem period still holds logs keeps one replica until retention has deleted them, then sets `bucketFrom` to 2024-04-01 or earlier.
