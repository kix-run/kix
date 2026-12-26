# clusters/test-loki-swap/monolithic.nix: swap fixture, first build. Loki
# as three pods of the loki package on a bucket, with two tenants and a
# rule, and two consumers that take it through the `loki` alias: loki-logs
# and Grafana's Loki data source (consumer.nix). microservices.nix is the
# same cluster with loki-microservices under the same instance name,
# bucket, and settings. The loki-swap check in flake.nix builds both and
# requires the consumers' manifests to match.
#
# kind-monolithic.nix and kind-microservices.nix are the same two builds
# with Cilium and default deny, on three workers (`.kind.json` beside
# them), for the kind run of the move between the packages. The
# compactor applies a delete request within minutes.
#
# What the kind run checks, with the steps in the header of
# kix/packages/experimental/loki-microservices/default.nix:
#   - Numbered lines pushed as each tenant through one package read back
#     through the other after each move, both ways, none missing or
#     repeated.
#   - A pod prints numbered lines through every move, and loki-logs loses
#     none of them.
#   - Grafana's data source answers after each move without a restart, and
#     the test rule's alert stays active in Alertmanager.
#   - What a delete request does across the moves.
#   - Deployed while the other package's pods run, each package's ingester
#     ring holds only its own pods.
#
# Build:   kix build loki-swap-monolithic
# Kind:    scripts/kind-for-test.sh loki-swap-kind-monolithic
#          then the steps, deploying loki-swap-kind-microservices
#
{ kix, packages }:
import ./common.nix {
  inherit kix packages;
  microservices = false;
  kind = false;
}
