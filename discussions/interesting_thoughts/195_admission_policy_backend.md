# 195: An admission policy backend for approvals

**Status:** Parked (2026-12-15). Comes back when a cluster needs a rule a namespace label cannot express.
**Related:** `../archive/194_who_approves_risk.md` §3.9, `../193_clusters_as_dependencies.md`

## What it is

Doc 194 enforces each instance's approvals in two places: at build time, where
Kix checks every pod it renders against that instance's `approve`, and in the
cluster, through each namespace's Pod Security label. A label holds one level
for a whole namespace, so in the cluster it cannot say:

- this workload may mount `/var/log` but no other host path;
- host network without privileged;
- one Linux capability rather than the level that allows it;
- one workload in a namespace rather than all of them;
- doc 193's node and host port limits for a tenant.

A generated `ValidatingAdmissionPolicy` per instance could say each of these,
so pods created outside Kix's build (by an operator, a tenant, or a person)
would meet the same limits as the pods Kix renders.

## Why it is parked

- No cluster needs it yet. The build check already holds Kix's own pods to
  the exact approval, and the label holds everything else to a level.
- It is a second enforcement path for the same rules, with tests against each
  Kubernetes specification version and targets that lack the API.
- Doc 193's tenant limits are the likeliest first driver. Revisit when grants
  of a whole cluster (doc 193 step 2) are built and a tenant needs a limit
  finer than a level.

## Where to start

hostPath prefixes, host network without privileged, and single capabilities,
read from the same `approve` data. `cluster.capabilities.podSecurityEnforcement`
(`kix/lib/modules.nix`) already exists for choosing the backend per target.
