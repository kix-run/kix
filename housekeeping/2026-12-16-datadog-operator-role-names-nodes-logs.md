# 2026-12-16 · `kix/packages/experimental/datadog-operator/` · The vendored datadog-operator ClusterRole grants `nodes/logs`, which does not exist.

The kubelet subresource is `nodes/log`, so the rule grants nothing and anything that reads node logs through it gets "forbidden". The same role also grants `deployments` in the core group, where no such resource exists. That second rule is harmless, because another rule grants `deployments` in `apps`. Both mistakes are upstream, in the role that `scripts/vendor-crds.py` copies unchanged. Report them upstream.
