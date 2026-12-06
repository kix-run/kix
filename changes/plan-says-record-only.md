+++
kind = "silent"
cli = ["kix plan"]
+++
`kix plan` and `kix deploy --dry-run` now exit `2`, where they used to exit `0`, when no objects need to change or be deleted but the build is not yet recorded as the cluster's active deployment. A script that runs `kix deploy` when the plan exits `2` now deploys in that case, and the deploy records the build without changing or deleting any objects. This can happen after an earlier deploy applied every object and then failed, or after `--only` deploys applied every change. Text and Markdown output also note that `kix deploy` will record the build. Plans with `--only` or `--offline` still exit `0` when they find no changes.
