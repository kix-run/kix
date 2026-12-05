# 2026-12-05 · `cli/kix/src/cluster/ops/resources.rs` · A volume claim a pod uses cannot finish its replace.

Under `--accept-migrations` Kix deletes a PersistentVolumeClaim whose fixed field changed and waits for it to go. The `kubernetes.io/pvc-protection` finalizer holds the claim until no pod uses it, and Kix does not stop the pod, so the wait times out. The plan does not say that a pod holds the claim.
