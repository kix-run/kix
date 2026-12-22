# 2026-10-02 · `cli/kix/src/cluster/readiness/mod.rs` · A package cannot declare that its first start takes longer than the default timeout.

A healthy first start that pulls a large image, waits for a StackGres
bootstrap Job, and runs schema migrations (`metabase`, `n8n`) can pass the
default limits: three minutes without progress, five in total. The package
states a 30-minute startup budget in its probes and
`progressDeadlineSeconds`, and the CLI does not read it. The person who
deploys has to know this and pass `--timeout`, which applies to every object
of the deploy, so a broken object then also takes that long to fail.

- `nats`: upstream's startup probe allows 15 minutes for `/healthz`.
- `kafka-cluster`: the operator restarts the nodes one at a time, and moves
  partitions off a broker before it removes the broker. Both take minutes on a
  healthy cluster.
- A Deployment or StatefulSet with `spec.minReadySeconds` waits that long
  once per rollout batch, so a rolling update of many replicas can pass five
  minutes. `wait_for_ready` raises the total limit by `minReadySeconds` only
  once.
