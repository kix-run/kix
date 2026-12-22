# 2026-12-22 · `cli/kix/src/cluster/readiness/declared.rs` · A failed-readiness rule for a condition type sees only the first condition of that type.

`find_condition` returns the first entry of `status.conditions` whose `type`
matches. A rule such as `{ type = "Warning"; reason = "KafkaStorage"; }`
therefore misses the warning when the object has another `Warning` before it.
Strimzi writes several `Warning` conditions on one object, each with its own
`reason`. `strimzi-kafka-operator` and `kafka-cluster` use such rules for a
refused storage change and a refused metadata version, so a deploy can report
success for one of these when an earlier warning hides it. The Kubernetes API
convention is one condition for each type, which the code assumes.
