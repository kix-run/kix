+++
kind = "fixed"
library = ["scope.mkCR"]
+++
Errors for unknown or invalid arguments passed to `scope.mkCR` (or `crd.out.mkCR`) now name `scope.mkCR` instead of the underlying `scope.mkResource` or `scope.mkClusterResource` call.
