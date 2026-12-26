+++
kind = "error"
packages = ["grafana"]
id = "K2007"
permanent = true
+++
If you set `settings.security.enable_frontend_sandbox_for_plugins`, `env.GF_SECURITY_ENABLE_FRONTEND_SANDBOX_FOR_PLUGINS`, or `env.GF_SECURITY_ENABLE_FRONTEND_SANDBOX_FOR_PLUGINS__FILE` on `grafana`, add each listed plugin that you do not trust to run without the sandbox to `settings.plugins.disable_plugins`, a comma-separated list of plugin IDs that Grafana does not load, then remove the setting. Grafana 13.4.1, which `grafana` now deploys, removed the frontend sandbox and ignores the setting, so the listed plugins would run in users' browsers without that isolation. The build now fails with `[K2007]` while the setting is present and not empty.
