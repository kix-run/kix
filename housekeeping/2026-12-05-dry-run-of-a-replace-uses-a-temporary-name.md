# 2026-12-05 · `cli/kix/src/cluster/ops/resources.rs` · The check of a replace can refuse a new object at a quota the old one still uses.

Before a replace deletes, Kix sends the new object as a dry-run create under a temporary name while the old object is still there. The check already leaves out the fields only one object may hold (`held` in `kix/lib/core/kind-facts.nix`). Two cases remain where Kubernetes refuses the check though the real create would pass once the old object is gone:

- a namespace at a ResourceQuota limit, for an object count or for `requests.storage` of a claim
- a Job under `kix.run/rerun` that runs again in a namespace at its `count/jobs.batch` quota, because a rerun goes through the same check

Kubernetes answers both with status 403 `Forbidden` and no `details.causes`, the same shape as a pod-security or webhook denial, so the answer cannot tell them from a real refusal. Quota is namespace state, not a field of the object, so the kind table cannot cover it. The refusal tells the reader to delete the old object by hand.

The refusal also prints the temporary name, such as `web-kix-dry-run-70068`, where the reader expects `web`.
