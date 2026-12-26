+++
kind = "added"
+++
`kix diff` between two builds (`--from <build>` or `--from-bundle`) names the objects a deploy would delete and recreate because a field that Kubernetes cannot change is different, as `kix plan` does. An object that would lose its stored data, such as a PersistentVolumeClaim whose storage class changes, is listed under `migrations` with the changed fields in `replaced`.
