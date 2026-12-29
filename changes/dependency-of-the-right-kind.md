+++
kind = "added"
+++
A package can declare `deps.<arg>.instanceOf`, which says which package a dependency must be an instance of. When you connect another instance, the error names the package to use and the fields that are missing. Kix's own packages use it for their operators, clusters, and servers, so `clickhouse-cluster` and `clickhouse-keeper` now give this error too instead of `attribute missing`.
