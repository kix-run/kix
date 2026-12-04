+++
kind = "added"
+++
`kix list packages <cluster>` now includes a `namespace` field in `-o json` and `-o yaml` output for each installed or imported instance (`available` packages omit it). Scripts no longer need to parse `status` to tell apart instances with the same name in different namespaces.
