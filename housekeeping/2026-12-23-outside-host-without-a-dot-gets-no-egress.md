# 2026-12-23 · `kix/lib/vocab/endpoints.nix` · A host outside the cluster whose name has no dot gets no network policy.

`kix.endpoints.isClusterHost` (`kix/lib/vocab/endpoints.nix`) treats a host
name without a dot as a Service in the cluster. When a `kix.mkImport` publishes
such a name for a server outside the cluster, a package that opens egress to
outside hosts, such as `rocketchat`, writes no rule for it. Under an enforcer
the application then fails with a connection timeout, and the build says
nothing. Seen on kind with a MongoDB in Docker named `mongo-ext`.

A short name for a Service in the same namespace is valid, so the function
cannot refuse it. A `kix.mkImport` whose `out` names such a host and lists no
Service could get a warning instead.
