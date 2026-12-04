+++
kind = "changed"
packages = ["experimental/clickhouse"]
+++
`clickhouse` now declares that it runs at availability level `"none"`, because it is a single server with no second copy of the data. An instance at a higher level runs at `"none"`, and Kix says so in a warning that gives the reason. Use `clickhouse-cluster` for replicas.
