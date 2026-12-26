# 2026-12-18 · `kix/packages/stable/victoria-metrics-cluster` · The vmauth load balancer in `extraSpec.requestsLoadBalancer` gets no spread and no check.

With `requestsLoadBalancer.enabled = true` and `spec.replicaCount = 3`, the
operator runs three vmauth pods in front of vminsert and vmselect, and at
`node` or `zone` nothing keeps them on separate nodes. The package neither
derives a spread for them nor runs `kix.availability.operandProblems` on
them, as it does for vminsert, vmselect, and vmstorage. Derive the spread
from the load balancer's pod labels and check the final spec, or lock
`requestsLoadBalancer` until it is.
