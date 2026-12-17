# 2026-12-16 · `cli/kix/tests/fixtures/operator-graphs/` · The operator-graph fixtures were recorded before the DNS policies were renamed.

`cert-manager.json` and the other recorded graphs hold objects named `coredns-egress` and `coredns-ingress`. The library no longer generates those names, so the fixtures no longer show what a build produces. The test `operator_graphs_keep_the_rights_of_held_workloads` still passes, because it reads bindings and roles, but a change that touches DNS policy objects would be tested against stale input. Re-record them with `record.sh`.
