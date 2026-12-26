# 2026-12-25 · `kix/packages/stable/valkey/scripts` · The package carries several hundred lines of shell that make Sentinel failover safe.

The scripts decide which pod starts as the primary, when Sentinel may promote a
pod, how a primary hands over, and where Sentinel finds the other pods. Upstream
has no maintained piece that does this, so each new fault costs us more code
and long tests with nodes that die.

Two things upstream could make parts of it unnecessary:

- valkey-io/valkey-operator. Its README says it is not ready for production, and
  it runs Valkey Cluster, not a primary with Sentinel. Look again when it
  supports Sentinel, or when clients of this package can use Valkey Cluster.
- valkey-io/valkey#5755, open: Sentinel waits for DNS in its only thread. The
  change proposed in valkey-io/valkey#5799 removes the lookup for each message
  between Sentinels, but not the one at each reconnect. The addresses in
  `/etc/hosts` (`follow_peers`) can go only when both are gone.

Before you add more failover code here, ask whether a standalone Valkey would do.
