# clusters/test-loki-microservices/main.nix: Loki in microservices mode on
# a bucket, each component spread over three nodes, under Cilium's
# default-deny policies.
#
# kind runs three workers, so availability `node` gives each component
# its count above `none`: three ingesters, one per node, and two of every
# other component but the compactor (`main.kind.json`). In `storage`: one
# Garage pod. In `monitoring`: prometheus-operator, which renders Loki's
# PodMonitor and alert rules, and an Alertmanager for the rulers' alerts.
# In `logs`: a garage-bucket with a key from the SOPS file test-garage.nix
# uses, Loki with tenants, a per-tenant limit, and a rule for `team-a`
# that always fires, and loki-logs, which ships every pod's log as
# `team-a` through the gateway. The compactor runs every minute and lets a
# delete request be cancelled for one minute, so a delete is applied
# within minutes. oom.nix is the same cluster with a querier memory limit
# that a heavy query exceeds.
#
# What the kind run checks:
#   - A pod pushes numbered lines through the gateway while the node of
#     one ingester is drained, and every line reads back afterwards.
#   - A ruler runs the rule group, and the alert reaches Alertmanager.
#   - A delete request sent through the gateway is applied, and the
#     deleted lines no longer read back.
#   - A tail over WebSocket through the gateway receives a line pushed
#     after it starts.
#   - A query through the gateway with X-Scope-OrgID answers, and one
#     without it is refused.
#   - With oom.nix deployed on the same kind cluster, a query that needs
#     more memory than a querier has stops that querier, and pushes go on.
#
# Build:   kix build loki-microservices
# Kind:    scripts/kind-for-test.sh loki-microservices
#
{ kix, packages }:
import ./common.nix {
  inherit kix packages;
  querierMemory = "1Gi";
}
