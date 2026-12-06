+++
kind = "silent"
cli = ["kix plan", "kix deploy --dry-run"]
+++
Update any script or CI check that assumes `kix plan` or `kix deploy --dry-run` exits `2` only when objects change or are deleted. Even with no object changes or deletions, both commands now exit `2` instead of `0` if the build is not yet recorded as the cluster's active deployment. This can happen if an earlier deploy applied every object before failing, or if `--only` deploys already applied every change. Scripts that run `kix deploy` on exit `2` need no changes: they now run `kix deploy`, which records the build without changing or deleting any objects. Text and Markdown plans also note that `kix deploy` will record the build. With `--only` or `--offline`, plans still exit `0` when there are no changes.
