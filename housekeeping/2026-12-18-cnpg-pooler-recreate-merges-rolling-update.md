# 2026-12-18 · `kix/packages/experimental/cnpg-pooler` · `extraSpec.deploymentStrategy.type = "Recreate"` merges over the package's `rollingUpdate`.

At `node` and `zone` the package sets `deploymentStrategy` to a no-surge
`RollingUpdate`. A user's `Recreate` deep-merges with it and keeps
`rollingUpdate`, which Kubernetes rejects for `Recreate`. Replace the whole
strategy when the user sets one, as envoy-gateway does.
