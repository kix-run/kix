+++
kind = "added"
+++
`kix list packages <cluster> -o json` now includes a `namespace` field on each installed or imported instance (omitted for `available` packages), so scripts can distinguish same-named instances across namespaces without parsing `status`.
