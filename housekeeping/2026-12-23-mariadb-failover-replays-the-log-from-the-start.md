# 2026-12-23 · `kix/packages/experimental/mariadb-cluster` · After a lost primary, a MariaDB replica stops and must be filled again.

mariadb-operator 26.10.2 clears the position of the other replicas after a
failover (`configureReplicaOpts` in `pkg/controller/replication/switchover.go`),
so they read the new primary's log from the beginning. The package sets
`log_slave_updates` and strict GTID mode so that such a replica stops with error
1950. Without strict mode, one test ended with a counter of 6 where the primary
had 9, and nothing reported it. The cost is about five minutes with one replica
fewer. A replica that was just filled and has an empty log of its own could still
replay. The upstream fix is https://github.com/mariadb-operator/mariadb-operator/pull/2046.
Look at both settings again when a release contains it.
