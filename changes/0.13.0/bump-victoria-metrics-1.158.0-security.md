+++
kind = "security"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-cluster"]
cve = ["GHSA-xf94-7395-3395", "GHSA-4rq4-m962-f6vc", "GHSA-pmpp-45mf-4rc3"]
+++
VictoriaMetrics 1.158.0 fixes three security issues. vmselect and vmstorage refuse `GET`, `HEAD`, and cross-origin browser requests at the endpoints that change state, such as `/api/v1/admin/tsdb/delete_series`, `/snapshot/create`, and `/internal/force_merge`, so a web page can no longer call them through the browser of a user who is logged in through a proxy that authenticates with cookies (GHSA-xf94-7395-3395). vmselect now joins several `extra_filters` or `extra_filters[]` query arguments with `and` instead of `or`, so a client can no longer read series outside the filters that an auth proxy such as vmauth adds (GHSA-4rq4-m962-f6vc). vmbackup no longer writes files outside its `-dst` folder during a server-side copy of a backup (GHSA-pmpp-45mf-4rc3). The images also move from Alpine 3.24.3 to Alpine 3.25.0.
