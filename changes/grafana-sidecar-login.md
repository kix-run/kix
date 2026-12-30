+++
kind = "security"
packages = ["grafana"]
+++
The sidecars of `grafana` that load dashboards and data sources send Grafana's admin login only to Grafana. If a server that a `*.url` key names needs a login, write it into the address: `https://<user>:<password>@<host>/<file>`.
