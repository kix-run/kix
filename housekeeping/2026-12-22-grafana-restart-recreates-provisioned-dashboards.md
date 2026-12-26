# 2026-12-22 · `kix/packages/stable/grafana` · Every restart of the Grafana pod deletes the dashboards that the sidecar loaded and creates them again.

The sidecar writes dashboards to an emptyDir, and Grafana starts before the
files are there. The `sidecarProvider` sets `disableDeletion = false`, so
Grafana removes the dashboards whose files are missing. It creates them again
when the files arrive, with a new `metadata.uid` and `creationTimestamp`
(seen on kind with Grafana 13.4.1). A dashboard that Grafana refuses to
create, such as a v2 spec without `apiVersion`, does not come back. We have
not checked what else a dashboard loses, such as stars, versions, and
permissions set in Grafana.
