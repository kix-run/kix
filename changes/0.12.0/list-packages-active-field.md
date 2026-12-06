+++
kind = "added"
cli = ["kix list packages"]
+++
`kix list packages <cluster>` now includes a boolean `active` field on each instance in `-o json` and `-o yaml` output (`available` packages omit it). `active` is `false` when an instance sets `optional = true` and no deployed instance requires it or references it in `deps`. Kix deploys nothing for inactive instances.
