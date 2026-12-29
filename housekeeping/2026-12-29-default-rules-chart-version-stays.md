# 2026-12-29 · `kix/packages/experimental/prometheus-default-rules/rules/chart.json` · Nothing proposes a newer version of the chart that the default alert rules come from.

`scripts/vendor-default-rules.py --version <version>` moves the rules to another version of kube-prometheus-stack, and CI checks that the rules match the version in `chart.json`. The bump workflows follow container images and charts that a package renders, so they do not see this version. The rules stay at 84.5.0 until somebody moves them, and the chart was at 96.13.1 on 29 December 2026.

A newer version can add alerts and change when an alert fires, so each move needs change records and a comparison of the rules. An entry for the chart in `.github/bump/sources.toml` could start that work, if the agent's instructions name the script.
