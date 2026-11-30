# 2026-11-30 · `kix/packages/experimental/n8n` · n8n refuses Kubernetes older than 1.25 on the strength of a support table alone.

The package sets top-level `meta.k8s.minVersion = "1.25"` with `[K1269]` (unreleased record `changes/n8n-k8s-range.md`). Its only evidence is `kubeVersion: ">=1.25.0-0"` in upstream's Helm chart (n8n-io/n8n-hosting). The package-authoring skill says that a support table alone does not justify a hard bound, and nothing shows that the package's objects or n8n fail on 1.24. The n8n 2.49.8 bump added the same range to `meta.k8s.supported` and kept the hard bound.

Decision required from a maintainer: drop the hard bound and `[K1269]` before the next release, so that 1.24 only warns, or name what fails on 1.24.
