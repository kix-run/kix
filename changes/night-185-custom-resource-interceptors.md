+++
kind = "added"
packages = ["experimental/arc"]
library = ["hooks.customResourceInterceptors"]
+++
Cluster modules can register `hooks.customResourceInterceptors`. Kix calls these hooks for each custom resource whose kind sets `factBehavior.endpoint = "terminate"`, and the custom resource requires the objects that the hooks return in `requires`. The `arc` package's `out.mkAutoscalingRunnerSet` now accepts `requires`, which lists objects the runner set waits for.
