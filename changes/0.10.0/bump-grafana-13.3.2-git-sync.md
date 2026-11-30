+++
kind = "fixed"
packages = ["grafana"]
+++
`grafana` 13.3.2 fixes a Git Sync bug. Creating a provisioned folder under a directory that already exists in the repository could give that directory's folder a new identity, which broke the permissions and dashboards under it. Creating a folder that already exists now returns HTTP 409, and the existing folders keep their identities.
