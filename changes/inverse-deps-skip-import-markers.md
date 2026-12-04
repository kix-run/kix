+++
kind = "fixed"
+++
`PackageInstance` resources no longer list build-only reference markers (such as markers from `scope.mkServiceRef` or `scope.mkCRDRef`) in their `kix.run/inverse-deps` annotation. Kix never applies those markers to the cluster, and listing them made `kix.run/inverse-deps` look as if it referenced another `PackageInstance`. No configuration changes are needed; the first deploy after upgrading updates affected `PackageInstance` records in the cluster.
