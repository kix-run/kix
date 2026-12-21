# 2026-12-17 · `kix/packages/experimental/infisical-operator/` · The leader-election Role grants `patch` on the Lease, which leader election never calls.

The pinned client-go Lease lock only gets, creates, and updates the Lease, so the `patch` verb grants a permission nothing uses. Remove it, as was done for arc, and check the operator's leader election on kind.
