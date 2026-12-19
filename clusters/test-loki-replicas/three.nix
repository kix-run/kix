# clusters/test-loki-replicas/three.nix: Loki as three replicas on a
# bucket, one per node, under Cilium's default-deny policies.
#
# kind runs three workers, so availability `node` places one Loki pod on
# each (`three.kind.json`). In `storage`: one Garage pod. In `monitoring`:
# prometheus-operator, which renders Loki's monitor and alert rules, and an
# Alertmanager for the ruler's alerts. In `logs`: a garage-bucket with a
# key from the SOPS file test-garage.nix uses, Loki with every chunk in the
# bucket (`bucketFrom` before 2024-04-01, so no filesystem period), a 1Gi
# claim per pod of the class the kind flavor's `platform-storage` names
# (the optional `storageClasses` dependency), tenants with per-tenant
# limits, and a rule for `team-a` that always fires. loki-logs ships every
# pod's log as `team-a`. one.nix is the same cluster with Loki at one pod
# on the claim of a `storage` instance, as before the move.
#
# What the kind run checks:
#   - A pod prints numbered lines on a node that stays up while the node
#     of one Loki pod is drained, and every line reads back afterwards,
#     through each pod.
#   - The ruler ring gives the rule group to one pod, and the alert reaches
#     Alertmanager.
#   - The delete API answers 403 on every pod.
#   - The move: deploy one.nix, write lines, delete the StatefulSet,
#     deploy this file on the same kind cluster, read the lines back, and
#     delete the old claim with `kix gc`.
#
# Build:   kix build loki-replicas
# Kind:    scripts/kind-for-test.sh loki-replicas
#          scripts/kind-for-test.sh loki-replicas-one, for the move
#
{ kix, packages }:
import ./common.nix {
  inherit kix packages;
  replicated = true;
}
