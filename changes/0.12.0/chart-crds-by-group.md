+++
kind = "error"
id = "K6655"
library = ["scope.helm.importChart", "kix.helmChart"]
permanent = true
+++
When a Helm chart uses the same resource kind in more than one API group, look up its CRDs with `crds."<group>/<Kind>"` (or `out.crds."<group>/<Kind>"`) instead of `crds.<Kind>`. Kix now stops the build with `[K6655]` when you read `crds.<Kind>` on such a chart and lists the `<group>/<Kind>` keys to use. Previously, when a chart defined multiple CRDs with the same kind, `crds.<Kind>` kept only the last one. Charts where each kind appears in only one API group still use `crds.<Kind>` and need no changes.
