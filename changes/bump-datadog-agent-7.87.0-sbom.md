+++
kind = "silent"
packages = ["experimental/datadog-agent"]
+++
If you collect container image SBOMs with `extraSpec.features.sbom.containerImage` in `datadog-agent` with `uncompressedLayersSupport = true` and without `overlayFSDirectScan = true`, Datadog Agent 7.87.0 scans containerd images from their unpacked layers instead of mounting them. The SBOMs then carry the tag `scan_method:overlayfs` instead of `scan_method:filesystem`. Datadog queries, monitors, and dashboards that filter on `scan_method:filesystem` stop matching them. Change those filters to `scan_method:overlayfs` when you upgrade.
