+++
kind = "fixed"
cli = ["kix plan"]
+++
`kix plan` now exits `2` and notes that `kix deploy` will still run when no objects need to change but the build is not yet recorded as the cluster's active deployment. This can happen after an earlier deploy applied every object and then failed. Previously, `kix plan` exited `0` and showed nothing left to do, so a CI job that deploys only when the plan exits `2` never recorded the build.
