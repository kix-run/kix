+++
kind = "silent"
packages = ["experimental/envoy-gateway-controller", "experimental/envoy-gateway"]
+++
A deploy that passed before can now fail because Envoy Gateway does not accept one of your policies. `kix deploy` now waits for the controller to accept every `BackendTrafficPolicy`, `ClientTrafficPolicy`, `SecurityPolicy`, `EnvoyExtensionPolicy`, and `EnvoyPatchPolicy` that it creates or changes, and fails when the controller does not. Before, the deploy reported success although the policy was not accepted. To find such policies before you upgrade, look for `Accepted` with status `False`, or no entry at all, in `status.ancestors` of these resources. If you rename a policy other than an `EnvoyPatchPolicy` but keep its target, the deploy now fails, because the controller refuses the new policy while the old one is on the cluster. Delete the old policy with `kubectl`, then deploy again.
