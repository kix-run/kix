+++
kind = "added"
library = ["kix.rules.reliability.replicasSeparated"]
+++
The scorecard rule `reliability.replicasSeparated` reports a Deployment or StatefulSet at availability `node` or `zone` whose own placement lets two replicas share a node or zone: a `ScheduleAnyway` spread, preferred pod anti-affinity, or a `DoNotSchedule` spread constraint without a `minDomains` of 2147483647. Its built-in level is `error`, which the default `scorecard.maxDefaultLevel` lowers to `warning`. To fix a finding, leave `topologySpreadConstraints` unset so Kix adds the limit, or build them with `kix.availability.spreadConstraints`. The rule lists each workload that sets `replicasPerDomain` at `info`, with its count and reason. Manifest rules receive the object's resolved `availability`, its `replicasPerDomain`, and `topology`.
