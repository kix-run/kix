+++
kind = "error"
id = "K3334"
library = ["kix.operandPolicy"]
packages = ["experimental/cdi"]
permanent = true
+++
Pass `operandOf` to every `kix.operandPolicy` call, and to `out.mkImporterPolicy`, `out.mkUploadServerPolicy`, and `out.mkClonerPolicy` on `experimental/cdi`. Omitting `operandOf` now stops the build with `[K3334]`. For pods created at runtime, set `operandOf` to the built resource those pods run for (such as `self.cluster`), `"<group>/<Kind>/<name>"` in the same namespace (such as `"postgresql.cnpg.io/Cluster/db"`), or `"<group>/<Kind>/<namespace>/<name>"` in another namespace. If `selector` matches a pod template in the build, set `operandOf = null`. On the `experimental/cdi` builders, pass the `DataVolume` (or owning `VirtualMachine`) for `mkImporterPolicy` and `mkUploadServerPolicy`, and the target `DataVolume` that CDI clones into for `mkClonerPolicy` (using `"cdi.kubevirt.io/DataVolume/<namespace>/<name>"` when cloning across namespaces).

Kix writes non-null `operandOf` values to `kix.run/operand-of`, and reads the annotation to check that the named resource exists in the build only when the policy selector matches no pod template and no `scope.mkServiceRef` selector in its namespace. `kix.run/operand-of` on Services, network policies, and PodDisruptionBudgets now also accepts the four-part cross-namespace form and `Ingress` resources (`"networking.k8s.io/Ingress/<name>"`), which `kix.expose` sets on network policies for cert-manager HTTP-01 solver pods.
