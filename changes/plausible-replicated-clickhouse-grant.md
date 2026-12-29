+++
kind = "fixed"
packages = ["experimental/plausible"]
+++
`plausible` starts again on a ClickHouse server with several replicas when its database user comes from `clickhouse-database`. ClickHouse 26.8 lets a user call `getMacro` only with the right to read `system.macros`, which the package did not ask for, so its `replicate` container failed at every start. The package now asks for it, and the next deploy grants it. A Plausible that uses ClickHouse's administrator was not affected.
