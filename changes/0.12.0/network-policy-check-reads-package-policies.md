+++
kind = "error"
id = "K7410"
permanent = true
+++
If a build fails with `[K7410]`, update the selector on the reported `NetworkPolicy` or `CiliumNetworkPolicy` so it matches a pod template in the same namespace. When an operator or controller creates the selected pods at runtime, set the `kix.run/operand-of` annotation (or pass `operandOf` to `kix.operandPolicy`) to the custom resource, built-in workload, or `Ingress` those pods run for: `"<group>/<Kind>/<name>"` in the same namespace, or `"<group>/<Kind>/<namespace>/<name>"` in another namespace. `kix.run/operand-of` on a `Service`, network policy, or `PodDisruptionBudget` can no longer point to a network policy such as `CiliumNetworkPolicy`.

`validation.networkPolicySelectsPods` now checks every `NetworkPolicy` (`spec.podSelector`) and `CiliumNetworkPolicy` (`endpointSelector`) defined in a package or cluster definition. Earlier releases skipped `CiliumNetworkPolicy` resources and policies labeled `kix.run/derived: "true"`. Kix still skips policies it generates automatically, and `CiliumNetworkPolicy` selectors that match labels Cilium sets itself (such as `io.kubernetes.pod.namespace` or `reserved:health`).
