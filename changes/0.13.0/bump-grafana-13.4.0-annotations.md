+++
kind = "silent"
packages = ["grafana"]
+++
Grafana 13.4.0, which `grafana` now deploys, ignores the `alertId` query parameter of `GET /api/annotations`. A request that filters alert annotations by `alertId` now gets the annotations of every alert rule, with no error. Before you upgrade, change scripts and dashboards that call this API to filter with `alertUID`, the alert rule's UID, or with `type=annotation` to list only annotations that no alert wrote. Responses still include `alertId`, and now include `alertUID` too.
