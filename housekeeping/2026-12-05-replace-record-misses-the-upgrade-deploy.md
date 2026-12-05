# 2026-12-05 · `cli/kix/src/cluster/ops/record.rs` · A fixed field that changes in the same deploy as the Kix upgrade is not replaced.

A deploy stores the fixed field records of its own build's revisions. A revision that an older Kix wrote gets them only when the new build names the same revision. An instance that changes in the upgrade deploy has a new revision, the old one keeps no record, and the plan applies the object in place.

For most fields Kubernetes then refuses the apply with its `immutable field changed` text, and the deploy stops with nothing lost. Removing `clusterIP: None` from a Service is different. Kubernetes accepts that apply with no error and leaves the Service headless. The new revision then records the Service as not headless, so no later deploy replaces it, and the Service stays headless until someone deletes it by hand.
