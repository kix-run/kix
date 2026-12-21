+++
kind = "changed"
library = ["scope.mkCR", "scope.mkResource"]
+++
Existing clusters and built-in packages need no changes. When a custom resource built with `scope.mkCR` (or `scope.mkResource` on `crd.out.cr`) sets `factBehavior` or `usesAtLeast`, its value now overrides any default declared on the CRD, matching `readiness`. Previously, the CRD declaration's `factBehavior` or `usesAtLeast` took precedence over the custom resource's own setting. `cluster.factBehavior` still overrides both.
