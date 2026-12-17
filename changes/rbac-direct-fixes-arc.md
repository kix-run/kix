+++
kind = "changed"
packages = ["experimental/arc"]
+++
The `arc` controller's leader-election Role no longer grants every verb on every Lease in its namespace. It grants `create` on Leases, and `get` and `update` only on the Lease named by `--leader-election-id`, which are the calls leader election makes. You do not need to change anything.
