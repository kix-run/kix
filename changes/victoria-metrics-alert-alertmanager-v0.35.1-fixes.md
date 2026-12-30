+++
kind = "fixed"
packages = ["victoria-metrics-alert"]
+++
`victoria-metrics-alert` runs Alertmanager v0.35.1, which sends a notification again when Discord, Slack, or Webex answers that it gets too many requests (HTTP 429). Alertmanager v0.33.1 dropped the notification. Alertmanager v0.35.1 also keeps an alert muted in several cases where v0.33.1 sent it although an inhibition rule covered it.
