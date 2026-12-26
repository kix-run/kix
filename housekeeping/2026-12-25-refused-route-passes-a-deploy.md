# 2026-12-25 · `kix/packages/experimental/gateway-api` · A deploy reports success when a Gateway refuses a route or a BackendTLSPolicy.

A Gateway API controller writes `Accepted=False` on an HTTPRoute that its
Gateway does not admit, and `ResolvedRefs=False` when a Service the route names
is missing. `kix deploy` still prints `Deploy complete`, and the address does
not work. The same holds for the other route kinds, and for a
`BackendTLSPolicy`, which is what makes the proxy check a backend's certificate.

The kinds declare no readiness. The rule now exists: `everyCondition` reads a
list whose entries have their own conditions (`status.parents` on a route,
`status.ancestors` on a policy), and Envoy Gateway's own policies use it in
`kix/packages/experimental/envoy-gateway-controller`.

These CRDs belong to every Gateway API implementation, so check first, with each
implementation Kix has a package for (Envoy Gateway, Cilium, and Traefik):

- Does it write an entry for every Gateway a route names? A route whose
  controller writes none would wait until the time limit.
- Which reasons does it clear on its own? Only the others belong in `failed`.
- Does it write `observedGeneration` on each condition?
- When does it write an entry for a `BackendTLSPolicy`? If only once a route uses
  the Service, a policy without such a route would wait until the time limit.
