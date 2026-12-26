# 2026-12-18 · `cli/kix/src/cluster/topology.rs` · The deploy warning for pods that share a node with node-bound data reads only Deployments and StatefulSets that Kix renders.

`assess_shared_domains` reads the hard spread constraints of the Deployments
and StatefulSets in the build. Pods an operator renders from a custom
resource never appear there, so ClickHouse Keeper, vmstorage, a RabbitMQ
cluster, a CloudNativePG cluster, and others like them get no warning when
two of their pods already share a node and keep data on it (a local or
hostPath volume). The first rollout under the new spread then stops at that
pod, as it would for a Kix-rendered StatefulSet.

To fix it, the CLI needs each operator set's hard spread and the selector of
its pods, from the build:

- The packages already compute both: each calls
  `kix.availability.operandProblems` with the final `podSpec` and the
  operator's selector (`podLabels`), and puts the spread in the custom
  resource.
- Export them, for example as an output record per operator set
  (`{ namespace; selector; topologySpreadConstraints; }`) that the bundle
  carries beside the manifests, or as an annotation on the custom resource
  that the CLI reads.
- `assess_shared_domains` would then treat each record as one more set:
  list the live pods that match the selector, and run the same node-bound
  and over-the-limit test.

Design questions to settle first: where the record lives so it does not
change resource identities, and whether `operandProblems` should return it
so no package can forget it.
