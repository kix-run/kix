+++
kind = "changed"
packages = ["experimental/arc"]
+++
No action is needed. The `arc` controller's leader-election `Role` now grants only the `Lease` permissions leader election uses: `create` on `leases`, and `get` and `update` on the controller's `Lease` (named by `--leader-election-id`). Previously, it granted `get`, `list`, `watch`, `create`, `update`, `patch`, and `delete` on every `Lease` in its namespace.
