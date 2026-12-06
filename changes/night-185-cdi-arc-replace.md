+++
kind = "changed"
packages = ["experimental/cdi", "experimental/arc"]
+++
If you use `cdi` or `arc`, deploy your current configuration once after upgrading Kix before changing a `DataVolume` `spec` or upgrading `arc` to a new major or minor version. That first deploy records the fields Kix now watches for replacement; until then, Kix updates existing objects in place as before. In `cdi`, changing `spec` on a `DataVolume` now deletes and recreates the `DataVolume` and its disk (requiring `--accept-migrations`) instead of failing when CDI's admission webhook rejects an in-place update. In `arc`, the `app.kubernetes.io/version` label on each `AutoscalingRunnerSet` now uses only the controller's major and minor version, such as `0.15`. Patch updates to `arc` no longer touch runner sets, and major or minor updates delete and recreate each runner set after the new controller is ready instead of leaving the controller to delete it.
