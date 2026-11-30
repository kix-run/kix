# 2026-11-30 · `kix/packages/experimental/n8n` · n8n refuses Kubernetes before 1.25 with only a support table as evidence.

The top-level `meta.k8s.minVersion = "1.25"` (`[K1269]`) rests on the `kubeVersion` of upstream's Helm chart, which the package-authoring skill says belongs in `meta.k8s.supported` alone. Nobody found an API the package uses that Kubernetes 1.24 does not serve, so clusters on 1.24 may be refused for no reason.
