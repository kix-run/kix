+++
kind = "added"
library = ["scope.mkCRD", "scope.mkCRDRef", "scope.helm.importChart", "kix.helmChart"]
+++
`scope.mkCRD`, `scope.mkCRDRef`, and `kix.mkImport` `crds` entries now accept `replaceOnChange`, a list of custom resource field paths that cannot be updated in place. When a build changes a listed field, `kix deploy`, `kix rollback`, and the Kix operator delete and recreate the custom resource (requiring `--accept-migrations` when it holds data). `scope.helm.importChart` and `kix.helmChart` also accept `kinds.<Kind> = { holdsData; replaceOnChange; }` for custom resource kinds in a chart (or `kinds."<group>/<Kind>"` when the chart uses the same kind name in multiple API groups). Each entry applies both to custom resources rendered by the chart and to custom resources built with `scope.mkCR` from `crds.<Kind>`, so stateful chart packages can declare whether their custom resources hold data.
