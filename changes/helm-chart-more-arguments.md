+++
kind = "added"
library = ["kix.helmChart"]
+++
`kix.helmChart` accepts `includeHooks`, `kubeVersion`, `extraFlags`, `extraEdges`, and `preserveAnnotationPrefixes`, and passes them to `scope.helm.importChart`. An inline chart no longer has to become a full package to set them.
