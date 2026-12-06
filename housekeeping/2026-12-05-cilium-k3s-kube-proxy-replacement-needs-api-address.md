# 2026-12-05 · `kix/packages/experimental/cilium` · Cilium with kube-proxy replacement on k3s needs the API server address, and nothing sets it.

With `values.kubeProxyReplacement = true` on a k3s cluster started with
`--disable-kube-proxy`, the Cilium agent cannot reach the API server through
the `kubernetes` Service, because nothing translates Service addresses until
the agent runs. The user must set `values.k8sServiceHost` and
`values.k8sServicePort`, and nothing in the package or the k3s flavour says
so. Every k3s node, server and agent, runs a local load balancer to the API
servers on `127.0.0.1:6444`, which works on every node
(`clusters/test-k3s-cilium.nix`). The k3s flavour could publish that address
as a cluster fact, and the cilium package could use it as the default when
kube-proxy replacement is on, or refuse to build without one.
