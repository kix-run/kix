+++
kind = "silent"
packages = ["experimental/datadog-agent"]
+++
If you collect container image SBOMs with `extraSpec.features.sbom.containerImage` in `datadog-agent`, Datadog Agent 7.87.0 reads image layers in place wherever it can, and tags those SBOMs `scan_method:overlayfs`. Before, it tagged them `scan_method:filesystem` when `uncompressedLayersSupport` was `true` and `overlayFSDirectScan` was not, and `scan_method:tarball` when `uncompressedLayersSupport` was off. Datadog queries, monitors, and dashboards that filter on the old tags can stop matching. Add `scan_method:overlayfs` to those filters when you upgrade.
