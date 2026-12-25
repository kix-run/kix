+++
kind = "silent"
packages = ["experimental/envoy-gateway-controller", "experimental/envoy-gateway"]
+++
A deploy that passed before can now fail because Envoy Gateway does not accept one of your policies. `kix deploy` now waits until the controller accepts every `BackendTrafficPolicy`, `ClientTrafficPolicy`, `SecurityPolicy`, `EnvoyExtensionPolicy`, and `EnvoyPatchPolicy`, and prints the controller's message when it does not. Before, the deploy reported success although the policy had no effect. To find such policies before you upgrade, look for `Accepted` with status `False` in `status.ancestors` of these resources. If you rename a policy but keep its target, delete the old one before you deploy, because the controller refuses the new one while the old one exists.
