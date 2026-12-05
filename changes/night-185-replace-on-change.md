+++
kind = "added"
library = ["scope.mkCRD", "scope.mkCRDRef", "scope.helm.importChart", "kix.helmChart"]
+++
`scope.mkCRD` and `scope.mkCRDRef` take `replaceOnChange`, a list of the fields of a custom resource that its controller refuses to change. When a build changes one, `kix deploy` deletes the custom resource and creates it again, as it does for the immutable fields of built-in kinds. `scope.helm.importChart` and `kix.helmChart` take `kinds.<Kind> = { holdsData; replaceOnChange; }` for the custom kinds a chart ships or renders, so a stateful chart package can now say whether its custom resources hold data.
