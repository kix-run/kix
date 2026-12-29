+++
kind = "changed"
packages = ["experimental/clickhouse-database"]
+++

A privilege taken out of `privileges` or `grants` of `clickhouse-database` is now taken from the user at the next deploy. Before, the user kept it. The user also loses privileges that were granted by hand, so put those you need into `grants`. Roles stay. Two instances that name the same user on one server now fail the build, because each would replace the other's privileges.
