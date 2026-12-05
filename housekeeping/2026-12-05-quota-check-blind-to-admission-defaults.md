# 2026-12-05 · `kix/lib/vocab/quota-use.nix` · The `[K9285]` quota check refuses pods whose values something outside the build fills in.

Kix sees only the LimitRanges in the build (`namespaces.<name>.limitRange` or a package's own) and `cluster.capabilities.fillsContainerRequests`. It refuses a namespace whose quota limits a CPU or memory value when any of these fills that value in at admission:
- GKE Autopilot without bursting, which sets each missing limit equal to the request (https://cloud.google.com/kubernetes-engine/docs/concepts/autopilot-resource-requests). Kix has no fact for limits that a platform fills in.
- A LimitRange created by hand or by another tool outside Kix.
- A mutating admission webhook, such as Kyverno, Gatekeeper's mutation, or the Vertical Pod Autoscaler.
The way around it today is to describe the same defaults with `namespaces.<name>.limitRange`, which also creates a second LimitRange.

A LimitRange that a package builds counts for the check, but Kix does not order it before the workloads in that namespace. A pod created before the LimitRange exists gets no defaults and is refused at deploy. `namespaces.<name>.limitRange` does not have this problem, because the namespace name carries the LimitRange's store path.
