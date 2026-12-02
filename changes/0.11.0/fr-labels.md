+++
kind = "fixed"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.mkJob"]
+++
`scope.mkDeployment`, `scope.mkStatefulSet`, `scope.mkDaemonSet`, and `scope.mkJob` (when `spec.selector` is set) now merge `spec.selector.matchLabels` into `spec.template.metadata.labels` when you set custom pod labels. Previously, setting `spec.template.metadata.labels` on a `Deployment`, `StatefulSet`, or `DaemonSet` without repeating the selector labels (such as `scope.selectorLabels`) failed with `"pod labels do not include all labels in spec.selector.matchLabels"`. Setting a selector key to a different value on the pod template still fails the build. Packages that already include the selector labels on the pod template produce the same manifests as before.
