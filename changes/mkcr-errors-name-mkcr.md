+++
kind = "fixed"
library = ["scope.mkCR"]
+++
Passing an unknown or disallowed argument to `scope.mkCR` (or `crd.out.mkCR`) now names `scope.mkCR` in the error message instead of `scope.mkResource` or `scope.mkClusterResource`.
