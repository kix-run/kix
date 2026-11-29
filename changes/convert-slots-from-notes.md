+++
kind = "fixed"
+++
When `kix plan` or `kix deploy` converts a deployment record written without a package index (such as records from before Kix 0.6) into `PackageInstanceRevision` resources, Kix now groups objects under their package instances instead of putting every object into one cluster-level revision with no package instances or lifecycles. Kix reads each object's instance from `kix.run/package` and `kix.run/package-namespace` on the live object, places each `PackageInstance` resource in its own instance's revision, and records the instance lifecycle from `kix.run/lifecycle`, leaving cluster-level objects and objects without package annotations at the cluster level.
