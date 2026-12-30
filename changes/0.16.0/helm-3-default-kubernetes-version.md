+++
kind = "silent"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
A chart that you render with `helmVersion = "3"` and without `kubeVersion` now sees Kubernetes 1.37 in `.Capabilities.KubeVersion` instead of 1.34, because that is the default of Helm 3.22.2. A chart that asks for the version can render different objects. If your cluster runs an older Kubernetes, set `kubeVersion` to its version. Charts that use Helm 4, the default, see 1.37 as before.
