# 2026-12-22 · `kix/packages/experimental/metrics-server` · The package refuses Kubernetes 1.33 and older, and nobody has recorded a failure there.

`meta.k8s.minVersion = "1.34"` stops the build on older clusters. Its only
source is the Compatibility Matrix in metrics-server's README, which the
package-authoring skill says is not enough for a refusal.
`meta.k8s.supported` now holds the same range and would only warn. Two unit
tests expect the refusal: `metrics-server-k8s-range.nix` and the package's
entry in `k8s-window.nix`.
