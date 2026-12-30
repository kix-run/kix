+++
kind = "fixed"
id = "K4947"
library = ["scope.mkCR", "scope.mkResource", "scope.mkClusterResource"]
+++
The build now fails with `[K4947]` when a custom resource sets a field that its `CustomResourceDefinition` does not define, a value of the wrong type, or a value outside an `enum`. Until now the build passed, and the Kubernetes API server refused the object during the plan or the deploy. The new always-on check `validation.customResourceMatchesSchema` compares every custom resource with the schema of its CRD when the build renders that CRD. If a build stops where it passed before, correct or remove the field that the message names. When the cluster runs a newer version of the CRD that has the field, update the package that renders the CRD. Kinds whose CRD the build only references with `scope.mkCRDRef` or `kix.mkImport` are not checked.
