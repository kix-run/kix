# 2026-11-30 · `.github/bump/sources.toml` · The `velero` entry still names the old repository `vmware-tanzu/velero`.

Velero moved to `github.com/velero-io/velero` in 1.19 (its release notes list this as a breaking change). GitHub redirects the old URL for now, so bump detection still works, but it stops working if the redirect goes away. The package's `crds/sources.txt` already uses `velero-io`. A bump agent cannot change `.github/`, so a person must update the entry.
