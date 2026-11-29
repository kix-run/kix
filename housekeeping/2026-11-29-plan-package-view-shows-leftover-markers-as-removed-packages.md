# The plan's package view shows a leftover import marker as a removed package

On a cluster whose records have no package index, `kix diff` and `kix plan --read-only` place objects by their package notes. An import-marker PackageInstance that an earlier Kix left on the cluster (such as `secret-ref-db`) then shows as a removed package with 0 resources. The orphan list already groups these markers on one line, but the package view does not know about them.

Option: have the package view skip objects that `lifecycle::is_marker` identifies, or group them as the orphan list does.
