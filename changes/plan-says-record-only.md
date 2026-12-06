+++
kind = "fixed"
cli = ["kix plan"]
+++
When no object needs to change but the build is not yet the cluster's active deployment, `kix plan` now says that `kix deploy` will record the build as the active deployment. Before, the plan showed nothing to do, while `kix deploy` still ran to record the build.
