+++
kind = "fixed"
cli = ["kix plan"]
+++
`kix plan` now notes when `kix deploy` will still run to record the build as the cluster's active deployment even though no objects need to change. This can happen after an earlier deploy applied every object and then failed. Previously, `kix plan` showed nothing left to do even though `kix deploy` still ran.
