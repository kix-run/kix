+++
kind = "fixed"
packages = ["grafana"]
+++
With Grafana 13.4.1, which `grafana` now deploys, a dashboard ConfigMap that changes to the v2 dashboard format without an `apiVersion` and a `spec` around it no longer replaces the loaded dashboard with an empty one. Grafana keeps the loaded dashboard until its pod restarts, and logs `dashboard appears to be in v2 format`. Grafana 13.4.1 also fixes a crash in dashboards with a constant variable that references itself, and public dashboards that did not render for a user signed in to another organization.
