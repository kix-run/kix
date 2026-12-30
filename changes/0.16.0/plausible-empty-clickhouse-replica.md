+++
kind = "changed"
packages = ["experimental/plausible"]
+++
`plausible` no longer starts when a ClickHouse replica answers but has lost its tables, as after a lost volume. Before, it started, and the replica stayed empty. The `replicate` container now stops and logs the command that removes the old entry from Keeper. After that, the next start creates the tables, and the replica copies the data. A replica that does not answer does not stop Plausible.
