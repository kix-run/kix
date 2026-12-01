# 2026-12-01 · `kix/lib/core/resource.nix` · An unknown argument passed to `scope.mkCR` is reported as passed to `scope.mkResource`.

`mkCR` hands its arguments to `consumerScope.mkResource` or `consumerScope.mkClusterResource`, so the unknown-argument error from `mkResourceFor` names that builder and not `scope.mkCR`, the one the package called. The kind and name in the message are right.
