# 2026-12-05 · `kix/lib/helm.nix` · An `importChart` `accept` key for an object the chart does not render is reported only when the instance ships a chart object.

`importChart` puts the entries for unrendered and replaced objects on every
wrapped chart resource as `_acceptAbsent`, and `kix/lib/eval/instance.nix`
reads them from the resources the instance ships. A package that calls
`importChart` with such a key and ships none of the chart's objects (it reads
`byKind` only to count them, or ships only `crds`) gets no
`scorecard.unusedAcceptance` finding, so the stale key stays. Reproduced with
a stub chart in `kix/lib/tests/units/scorecard-accept.nix`: the report held no
finding for `accept."DaemonSet/agent"`.
