+++
kind = "silent"
library = ["scope.helm.importChart", "importChartCrds", "kix.helmChart"]
+++
If a package imports a Helm chart that renders `metadata.finalizers`, check how you remove those objects. Kix now keeps the finalizers on the objects it deploys from the chart, and deleting such an object waits until the chart's controller removes its finalizers. Keep the controller running until those objects are gone, and do not remove the package and its controller in the same deploy. Kix also keeps other metadata the chart renders, apart from `ownerReferences` and the fields the Kubernetes API server sets, such as `uid` and `creationTimestamp`. Before, Kix kept only `name`, `namespace`, `labels`, and `annotations`. The first deploy after upgrading adds the kept fields to existing objects.
