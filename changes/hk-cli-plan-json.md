+++
kind = "added"
+++
`kix plan` now prints the plan document with `-o json` and `-o yaml` without `--read-only`, so a script can read the plan that the server-side dry run checked. `--detail` now works without `--read-only` too.
