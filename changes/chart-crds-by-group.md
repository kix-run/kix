+++
kind = "error"
id = "K6655"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
If a Helm chart defines the same custom resource kind in more than one API group, use `crds."<group>/<Kind>"` instead of `crds.<Kind>` to reach its CRD handles. Before, `crds.<Kind>` silently picked one of the groups. Now the bare key fails the build with `[K6655]` and lists the keys to use. Charts that define each kind in a single API group are not affected.
