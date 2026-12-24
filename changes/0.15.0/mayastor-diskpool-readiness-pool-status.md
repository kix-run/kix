+++
kind = "fixed"
packages = ["experimental/mayastor"]
+++
`kix deploy` no longer fails on a healthy Mayastor `DiskPool` after one of its nodes restarts. The DiskPool operator sets the `PoolReady` condition to `False` when it loses a pool's node, and does not set it back to `True` once the pool is `Online` again, so the deploy waited on that condition until it timed out. A `DiskPool` is now ready while its `status.pool_status` is `Online`, which the operator keeps current. A pool that is `Offline`, `Degraded`, `Faulted` or `Unknown` still stops the deploy.
