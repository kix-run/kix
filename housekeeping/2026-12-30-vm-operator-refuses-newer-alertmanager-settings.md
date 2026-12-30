# 2026-12-30 · `kix/packages/stable/victoria-metrics-operator` · The VictoriaMetrics operator v0.76.0 does not know the settings of Alertmanager v0.35.

`victoria-metrics-alert` runs Alertmanager v0.35.1, and the operator checks
the configuration with the code of Alertmanager v0.34.2. It refuses a setting
that is new in v0.35, such as Slack's `post_updates_to_thread`, and reports it
only in the status of the VMAlertmanager. It also writes the event recorder's
outputs without the name that v0.35 requires, so an Alertmanager with
`alertmanager.extraSpec.eventRecorder` does not start. The operator's commit
56ee3dd1 (pull request 2885) repairs the names, and no release has it yet. The
header of `victoria-metrics-alert` states both limits, so change it when the
operator moves.
