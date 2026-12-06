+++
kind = "fixed"
+++
When `kix deploy` or `kix rollback` stops while preparing the deployment record (for example, if Kix cannot create the `Activation` or a `PackageInstanceRevision`), the summary now states that no objects in the build were applied, changed, or deleted, though the `Activation` object (with no status) and some `PackageInstanceRevision` objects may have been created. It also notes that the deployment record was neither started nor marked `Failed` and shows which deployment record remains `Active`. Previously, the summary reported that the deployment record was marked `Failed` and told you to fix failed resources.
