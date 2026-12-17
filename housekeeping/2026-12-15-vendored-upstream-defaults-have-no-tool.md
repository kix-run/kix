# 2026-12-15 · `kix/packages/experimental/vcluster/defaults.json` · No script refreshes upstream defaults a package vendors, so a bump can leave them at the old release.

vCluster parses its config strictly and merges no defaults, so the package vendors `config/values.yaml` at the pinned tag as JSON. `scripts/vendor-crds.py` handles CRDs and roles only, and the bump workflow has no step for other vendored upstream files. A bump that moves `release` and forgets defaults.json starts the new control plane with the old release's defaults. The package header names the command; nothing checks it.
