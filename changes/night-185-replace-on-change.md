+++
kind = "added"
library = ["scope.mkCRD", "scope.mkCRDRef", "scope.helm.importChart", "kix.helmChart"]
+++
`scope.mkCRD`, `scope.mkCRDRef`, and `kix.mkImport` `crds` entries now accept `replaceOnChange`, a list of custom resource field paths that cannot change in place. When a build changes one of those fields, `kix deploy`, `kix rollback`, and the Kix operator delete and recreate the custom resource (requiring `--accept-migrations` when it holds data). `scope.helm.importChart` and `kix.helmChart` also accept `kinds.<Kind> = { holdsData; replaceOnChange; }` for custom resource kinds that a chart defines or renders, applying to both chart-rendered resources and `crds.<Kind>` handles so stateful chart packages can declare whether their custom resources hold data.
