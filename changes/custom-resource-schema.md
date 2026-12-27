+++
kind = "error"
id = "K4947"
permanent = true
library = ["scope.mkCR", "scope.mkResource", "scope.mkClusterResource"]
+++
In custom packages and cluster definitions, correct any custom resource that sets a field its `CustomResourceDefinition` does not define, a value of the wrong type, or a value outside an `enum`. The new always-on check `validation.customResourceMatchesSchema` compares every custom resource with the schema of its CRD when the build renders that CRD, and stops the build with `[K4947]` on a mismatch. Before, the build passed and the Kubernetes API server refused the object during the plan or the deploy. Kinds whose CRD the build only references with `scope.mkCRDRef` or `kix.mkImport` are not checked.
