+++
kind = "changed"
packages = ["grafana"]
+++
Grafana 13.4.1, which `grafana` now deploys, refuses some requests that 13.4.0 allowed. A user can no longer move a dashboard to a folder where they have higher permissions on it, such as from a shared folder to a folder they created. Grafana answers `403` with `cannot move a dashboard to a folder where you have higher permissions`, and an administrator can still move the dashboard. If you turned on the experimental `provisioningExport` feature, only administrators can now start push and migrate jobs in Git Sync.