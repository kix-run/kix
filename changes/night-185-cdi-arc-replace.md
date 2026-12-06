+++
kind = "changed"
packages = ["experimental/cdi", "experimental/arc"]
+++
If you use `cdi` or `arc`, deploy your current configuration once after upgrading before changing a `DataVolume` `spec` or upgrading `arc`'s controller version. In `cdi`, changing `spec` on a `DataVolume` now deletes and recreates the `DataVolume` and its disk when you pass `--accept-migrations`, instead of stopping when CDI's webhook rejects the update. In `arc`, the `app.kubernetes.io/version` label on each `AutoscalingRunnerSet` now holds only the major and minor version of the controller, such as `0.15`. A patch release leaves runner sets unchanged. A major or minor release deletes and recreates each runner set after the new controller is ready, so runner sets no longer disappear until a follow-up `kix deploy --reconcile`. Kix replaces an existing object only after a deploy with this version has recorded those fields on the cluster; until then, changes are applied in place as before.
