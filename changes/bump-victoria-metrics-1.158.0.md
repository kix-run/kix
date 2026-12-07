+++
kind = "silent"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-cluster"]
touches-data = true
+++
`victoria-metrics-agent`, `victoria-metrics-alert`, and `victoria-metrics-cluster` now run VictoriaMetrics 1.158.0, up from 1.157.0. vmstorage now writes only its per-day index, and VictoriaMetrics says: "Downgrading makes data ingested by the new version not searchable." Data stored before the upgrade stays searchable, also after a move back. To go back, deploy the previous Kix release, and expect queries to miss the samples written while 1.158.0 ran. vmselect and vmstorage also refuse `GET` requests at the endpoints that change state, such as `/api/v1/admin/tsdb/delete_series`, `/snapshot/create`, and `/internal/force_merge`. Before you upgrade, change any script or job that calls them with `GET` to use `POST`. vmselect now joins several `extra_filters` arguments in one query with `and` instead of `or`. To match series that fit any of several filters, put them in one argument, such as `extra_filters={env="prod" or team="dev"}`. The first deploy restarts each VictoriaMetrics pod once.
