# 2026-12-05 · `cli/kix/src/cluster/ops/resources.rs` · The check of a replace can refuse a new object only because the old one still exists.

Before a replace deletes, Kix sends the new object as a dry-run create under a temporary name while the old object is still there. Kubernetes then refuses a new object that needs something the old one holds, though the real create would pass once the old one is gone. Any refusal stops the replace, and the reader has to delete the old object by hand. Known cases:

- a PriorityClass with `globalDefault: true` whose `value` changes ("Only one default can exist")
- a Service with an explicit `nodePort` that the live Service uses
- a namespace at a ResourceQuota limit, for an object count or for `requests.storage` of a claim
- a Job under `kix.run/rerun` that runs again in a namespace at its `count/jobs.batch` quota, because a rerun goes through the same check

Kubernetes answers the quota and PriorityClass cases with status 403 `Forbidden` and no `details.causes`, the same shape as a pod-security or webhook denial. It answers the port case with 422 `Invalid` and a `FieldValueInvalid` cause, the same shape as a truly invalid field. So the answer cannot tell these from a real refusal.

One option: `kix/lib/core/kind-facts.nix` lists, for each kind, the fields the old object holds exclusively (PriorityClass `globalDefault`, Service `nodePort`s). The check sends the new object without them, and the plan says those fields were not checked. This is structural and keeps one owner. Its costs: those fields go unchecked before the delete, the table needs upkeep per kind, and quota is namespace state, so the quota cases stay manual.

The refusal also prints the temporary name, such as `web-kix-dry-run-70068`, where the reader expects `web`.
