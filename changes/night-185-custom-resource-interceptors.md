+++
kind = "added"
packages = ["experimental/arc"]
library = ["hooks.customResourceInterceptors"]
+++
Cluster modules can now register `hooks.customResourceInterceptors` for custom resources whose kind sets `factBehavior.endpoint = "terminate"`. Each hook can return `resources` to add to the package instance and `requires` to add to the custom resource's dependencies, so Kix applies those objects before the custom resource and deletes them after it. On `experimental/arc`, `out.mkAutoscalingRunnerSet` now accepts an optional `requires` list for resources that must be applied before the `AutoscalingRunnerSet` and deleted after it.
