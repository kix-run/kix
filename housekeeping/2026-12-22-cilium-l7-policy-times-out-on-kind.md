# 2026-12-22 · `kix/packages/experimental/cilium` · A CiliumNetworkPolicy with an HTTP rule blocks every request on kind.

On the `consumers-cilium` test cluster, a policy with
`rules.http: [ { method: GET, path: "/" } ]` makes every request to its pod
time out, also the `GET /` it allows. The same policy without `rules` works.
Cilium 1.20.5 and 1.20.6 both do it, on kind with Kubernetes 1.35.0 and a
Linux 6.18.66 host. Cilium's policy log shows `action redirect`, and the
packet count of the TPROXY rule in the `CILIUM_PRE_mangle` chain rises, but
the count of the rule in `CILIUM_INPUT` that accepts proxy traffic stays 0. The
packet is lost between the two, before it reaches Envoy. Nobody has checked
whether a plain Helm install of Cilium does the same on this host, so the cause
can be the package, kind, or the kernel. No test cluster has an HTTP rule, so
nothing catches a break in Envoy.
