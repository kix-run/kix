+++
kind = "silent"
packages = ["experimental/clickhouse-database"]
+++
Before you upgrade, put every privilege that you granted by hand to a user of `clickhouse-database` into `grants`. The first deploy takes away all privileges that neither `privileges` nor `grants` names. Roles stay. From then on, a privilege that you take out of `privileges` or `grants` is taken from the user at the next deploy. Before, the user kept it.
