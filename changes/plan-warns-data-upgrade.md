+++
kind = "added"
+++
The plan of `kix plan`, `kix deploy`, `kix rollback`, and `kix diff` now warns when stored data may move to a newer version, so you can take a backup before you deploy. It lists each object whose `dataVersion` rises, with both versions. When only the build or only the cluster has a `dataVersion`, Kix cannot compare them, and the plan lists the object if the deploy changes more than its metadata. This includes a rollback to a build made before its package set `dataVersion`. The warning does not stop a deploy or change an exit code. In JSON output, these objects are under `data_version_changes`.
