+++
kind = "silent"
packages = ["victoria-metrics-alert"]
+++
Alertmanager v0.35.1, which `victoria-metrics-alert` now runs, can mute alerts that v0.33.1 sent. This concerns you only if one alert can match both the `source_matchers` and the `target_matchers` of the same rule in `inhibit_rules`. An example is a rule in which `critical|warning` mutes `warning|info`: while a critical alert fires, v0.35.1 mutes every warning with the same `equal` labels, and v0.33.1 still sent some of them. Before you upgrade, look for such rules. If those alerts must still arrive, narrow `target_matchers` so that they no longer match them, or add labels to `equal`.
