# 2026-12-05 · `kix/lib/eval/instance.nix` · A package can add to an instance's hook resources by writing `_injectedResources` on a workload.

`_scopeInjectedResources` reads `_injectedResources` from every part, and nothing checks that a workload interceptor set it. A package that writes `mkDeployment { ... } // { _injectedResources = [ policy ]; }` puts its own resource in `_hookResources`. Check 12 skips a network policy found there (`hookBuiltPaths` in `kix/lib/eval/cluster.nix`), and the resource also escapes the package's warning names.
