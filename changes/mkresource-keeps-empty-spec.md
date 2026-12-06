+++
kind = "fixed"
library = ["scope.mkResource", "scope.mkCR"]
+++
`scope.mkResource`, `scope.mkCR`, and the other resource builders now render `spec: {}` when a package passes `spec = { }`. Before, Kix dropped an empty `spec`, so a custom resource whose definition requires `spec`, such as StackGres's SGPoolingConfig or SGScript, failed when `kix deploy` applied it. A resource built without a `spec` argument still has no `spec`. None of the packages in Kix passes an empty `spec`, so their objects do not change.
