+++
kind = "fixed"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.mkJob"]
+++
Labels set on a workload's pod template (`spec.template.metadata.labels`) now add to the selector labels instead of replacing them. Before, a `scope.mkDeployment`, `scope.mkStatefulSet`, or `scope.mkDaemonSet` call that set only its own template labels failed with "pod labels do not include all labels in spec.selector.matchLabels", and the package had to repeat `scope.selectorLabels` there. A `scope.mkJob` call that sets `spec.selector` gets the same merge. A template label that gives a selector key a different value still fails the build. Packages that already list the selector labels on the template build the same manifests as before.
