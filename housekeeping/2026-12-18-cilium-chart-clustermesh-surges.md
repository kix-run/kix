# 2026-12-18 · `kix/packages/experimental/cilium` · In the chart delivery, a clustermesh-apiserver with several replicas may surge.

When Kix renders the Cilium chart itself, the chart gives the
clustermesh-apiserver Deployment `maxSurge: 1`. Nobody has tried it with
`clustermesh.useAPIServer = true` and several replicas at `node` or `zone`:
check whether the build refuses it with `[K1335]` or fills in `maxSurge = 0`,
and if it refuses, set the rollout in the package's values as the
HelmChartConfig delivery now does.
