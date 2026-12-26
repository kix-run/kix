# 2026-12-18 · `kix/packages/experimental/envoy-gateway` · An Envoy proxy with `envoyHpa` and one replica gets no spread.

The package spreads the proxy only when it runs more than one replica, so a
`proxySpec` that sets `envoyHpa` with `replicas = 1` lets the autoscaler add
replicas that share a node. The build refuses the same case for workloads Kix
renders with [K4298]. `kix.availability.operandProblems` could take the
autoscaler into account, or the package could treat an `envoyHpa` as
autoscaled.
