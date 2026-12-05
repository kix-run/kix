+++
kind = "changed"
packages = ["experimental/cdi"]
+++
`cdi` with CDI v1.67.0 behaves differently in three ways. CDI now fills the StorageProfile for the `rancher.io/local-path` provisioner that kind and k3s use, so a DataVolume there binds without `storage.accessModes`. An import with `pullMethod = "node"` now mounts the image as a Kubernetes image volume, so it needs a cluster that serves image volumes, which Kubernetes does by default from 1.35. Kix now warns on Kubernetes versions outside 1.36 to 1.37, the versions CDI v1.67.0 tests, where it warned outside 1.35 to 1.36.
