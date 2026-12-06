+++
kind = "fixed"
+++
`kix deploy` and `kix rollback` now update the active deployment record even when no cluster resources need to change, such as after a failed deploy that had already applied every resource. Previously, `kix deploy` printed "Nothing to apply", marked the failed record `Superseded`, and exited without recording the build as the active deployment. After a failed first deploy, that left the cluster with no `Active` deployment record. The next deploy then planned every package as added and applied immutable-field changes (such as a Deployment's `spec.selector`) in place instead of replacing the object.
