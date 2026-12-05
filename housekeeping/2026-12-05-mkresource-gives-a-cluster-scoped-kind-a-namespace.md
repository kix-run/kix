# 2026-12-05 · `kix/lib` · `scope.mkResource` accepts a cluster-scoped kind and gives it the instance's namespace.

A PriorityClass built with `scope.mkResource` in place of `scope.mkClusterResource` gets `metadata.namespace`. Kubernetes drops the namespace, so the live object never matches what Kix recorded. Every deploy applies the object again, and a change to a fixed field is never planned as a replace. The build gives no warning.
