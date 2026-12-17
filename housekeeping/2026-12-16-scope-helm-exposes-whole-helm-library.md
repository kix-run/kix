# 2026-12-16 · `kix/lib/scope/default.nix` · `scope.helm` hands packages everything `kix/lib/helm.nix` returns.

`mkScope` does `inherit rbac helm`, so `scope.helm` holds every export of `helm.nix`: render internals such as `helmTemplateDerivation`, `isClusterScopedKind`, and the `wrapHelmResource` refusal, as well as `importChart`, `importChartCrds`, and `fetchHelmChart`. Packages use only `importChart` and `fetchHelmChart`. Nothing like `surface.nix` decides what this part of `scope` offers, so any helper added to `helm.nix` becomes package API by accident.
