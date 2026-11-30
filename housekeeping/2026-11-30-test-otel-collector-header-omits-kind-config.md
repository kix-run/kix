# 2026-11-30 · `clusters/test-otel-collector.nix` · The header does not say how to create its kind cluster.

The package-authoring skill says a test cluster's header gives the kind config (no default CNI, so its Cilium enforces policy). This header names no kind config, so a bump agent may create kind's default cluster, which runs kindnet as a second CNI beside the Cilium the cluster installs. I used a `disableDefaultCNI` config from `/tmp` for the 0.166.0 bump and did not test the default cluster. Add the kind config to the header, or say that the default cluster works.
