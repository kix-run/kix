+++
kind = "added"
library = ["scope.mkCRD", "scope.mkCRDRef", "scope.helm.importChart", "kix.helmChart"]
+++
`scope.mkCRD`, `scope.mkCRDRef`, and `kix.mkImport` `crds` entries now accept `replaceOnChange`, a list of custom resource field paths that cannot change in place. When a build changes one of those fields, `kix deploy`, `kix rollback`, and the Kix operator delete and recreate the custom resource, requiring `--accept-migrations` if it holds data. `scope.helm.importChart` and `kix.helmChart` also accept `kinds.<Kind> = { holdsData; replaceOnChange; }` for custom resource kinds that a chart defines or renders. Each entry applies to custom resources the chart renders and to custom resources built with `scope.mkCR` from `crds.<Kind>`, so stateful chart packages can declare whether their custom resources hold data. When a chart has the same kind in more than one API group, key each entry as `"<group>/<Kind>"`.
