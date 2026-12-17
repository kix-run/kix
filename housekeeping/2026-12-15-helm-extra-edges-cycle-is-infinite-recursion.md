# 2026-12-15 · `kix/lib/helm.nix` · A cycle made by `extraEdges` fails with Nix's "infinite recursion" instead of naming the cycle.

Ordering the vcluster chart's StatefulSet after its own Service with `extraEdges` closes a loop with the inferred edge (a Service waits for the workload it selects), and the build stops with a bare `error: infinite recursion encountered`. Nothing names the two objects or the edge that closed the loop, so the user cannot tell which setting caused it. `extraEdges` can also only add edges, so there is no way to drop the inferred one.
