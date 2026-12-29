# 2026-12-29 · `kix/packages/experimental/kubevirt` · `virtctl port-forward` and `virtctl ssh` cannot reach a virtual machine under network policy.

virt-api opens the connection to the virtual machine's virt-launcher pod
itself (`pkg/virt-api/rest/dialers.go`, KubeVirt v1.10.0). The package's
policy for virt-api (`operandPolicies.virtApi` in
`kix/packages/experimental/kubevirt/default.nix`) allows only DNS, the API
server, and virt-handler on 8186. The console and VNC go through virt-handler
and work.

Repair: egress from virt-api to `kubevirt.io=virt-launcher` in every
namespace, as in KubeVirt's own `newVirtApiToLaunchersNP`, and a sentence in
the header that the consumer must admit virt-api at the launcher pods. Read in
the code; to prove it, run `virtctl port-forward` against a running virtual
machine on a cluster with Cilium.
