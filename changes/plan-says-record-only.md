+++
kind = "silent"
cli = ["kix plan", "kix deploy --dry-run"]
+++
`kix plan` and `kix deploy --dry-run` now exit `2` instead of `0` when no objects need to change or be deleted, but the build is not yet recorded as the cluster's active deployment (for example, after an earlier deploy applied every object and then failed, or after `--only` deploys applied every change). A script that runs `kix deploy` on exit `2` now deploys in this case and records the build without changing or deleting any objects, where before it did nothing and the build was never recorded, and a script that treats `0` as "nothing to deploy" will now see `2`. Text and Markdown plan output also print a note that `kix deploy` will record the build; with `--only` or `--offline`, plans still exit `0` when there are no changes.
