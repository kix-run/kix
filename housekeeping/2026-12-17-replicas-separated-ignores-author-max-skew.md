# 2026-12-17 · `kix/lib/rules/reliability.nix` · `reliability.replicasSeparated` passes an author's limit constraint with `maxSkew` above 1 and no `replicasPerDomain`.

A pod template whose own `DoNotSchedule` spread on the host key sets `minDomains = 2147483647` and `maxSkew = 2` lets two replicas share a node. The rule accepts it, and Kix asks for no reason, although `replicasPerDomain` exists to record why a node may hold more than one replica. The rule could compare the constraint's `maxSkew` with `replicasPerDomain.count`, or 1.
