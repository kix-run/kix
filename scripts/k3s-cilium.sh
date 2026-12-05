#!/usr/bin/env bash
# k3s-cilium.sh: run Cilium with kube-proxy replacement on k3s, in Docker
# through k3d, and check that ServiceLB forwards to a LoadBalancer Service.
#
# Creates the cluster with scripts/k3s-for-test.sh, deploys
# clusters/test-k3s-cilium.nix with `kix deploy`, then checks:
#   - the echo server's LoadBalancer Service answers on every node address
#   - a pod reaches the Service's cluster IP
#   - each ServiceLB pod forwards a connection to the Service. Each one
#     rewrites the packets to the cluster IP in its own network namespace,
#     which fails with "No route to host" while Cilium load-balances
#     Services only when a pod's socket connects.
#
# Requests to node addresses come from a container on the k3d network.
# Requests to pod addresses come from a pod in the cluster.
#
# Usage: scripts/k3s-cilium.sh [--keep]
set -euo pipefail
cd "$(dirname "$0")/.."

KEY=k3s-cilium
NAME=kix-$KEY
CTX="k3d-$NAME"
KEEP=${1:-}
NIX="nix --extra-experimental-features nix-command --extra-experimental-features flakes --extra-experimental-features pipe-operators"
# A kubeconfig of its own, so the shared one keeps its current context.
export KUBECONFIG="${TMPDIR:-/tmp}/kc-$NAME"

need() { command -v "$1" >/dev/null || { echo "missing: $1"; exit 1; }; }
need kubectl; need nix; need docker; need jq

if command -v k3d >/dev/null; then K3D=(k3d); else K3D=(nix --extra-experimental-features "nix-command flakes" shell nixpkgs#k3d -c k3d); fi
if ! "${K3D[@]}" cluster get "$NAME" >/dev/null 2>&1; then
  scripts/k3s-for-test.sh "$KEY" --name "$NAME" --kubeconfig "$KUBECONFIG" >/dev/null
fi

# The CLI from this checkout. It builds the cluster, applies in dependency
# order and waits for readiness, so a deploy that returns is the first check.
$NIX run .#kix -- deploy "$KEY" --context "$CTX" -y --timeout 15m

k() { kubectl --context "$CTX" "$@"; }
fail=0
check() { local desc=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok:   $desc"; else echo "FAIL: $desc"; fail=1; fi; }
answers() { [ "$1" = "hello from k3s" ]; }
# GET a URL from a container on the k3d network, outside the cluster.
outside() { docker run --rm --network "k3d-$NAME" busybox:1.36 wget -qO- -T 5 "$1" 2>&1 || true; }
# GET a URL from a pod in the cluster.
inside() { k -n default exec client -- wget -qO- -T 5 "$1" 2>&1 || true; }

k -n default run client --image=busybox:1.36 --restart=Never --command -- sleep 3600 >/dev/null 2>&1 || true
k -n default wait --for=condition=Ready pod/client --timeout=120s >/dev/null

# ServiceLB writes a node's address to the Service once its pod on that
# node is ready, and Cilium then serves the address.
NODES=$(k get nodes -o name | wc -l)
for _ in $(seq 60); do
  [ "$(k -n echo get svc echo-server -o jsonpath='{range .status.loadBalancer.ingress[*]}{.ip}{"\n"}{end}' | grep -c .)" -ge "$NODES" ] && break
  sleep 2
done

echo "== the Service from outside the cluster"
check "ServiceLB lists all $NODES node addresses on the Service" test \
  "$(k -n echo get svc echo-server -o jsonpath='{range .status.loadBalancer.ingress[*]}{.ip}{"\n"}{end}' | grep -c .)" -ge "$NODES"
for ip in $(k -n echo get svc echo-server -o jsonpath='{.status.loadBalancer.ingress[*].ip}'); do
  check "the LoadBalancer Service answers on node $ip" answers "$(outside "http://$ip/")"
done

echo "== the Service from a pod"
CLUSTER_IP=$(k -n echo get svc echo-server -o jsonpath='{.spec.clusterIP}')
check "a pod reaches the cluster IP $CLUSTER_IP" answers "$(inside "http://$CLUSTER_IP/")"

echo "== ServiceLB's pods"
for ip in $(k -n kube-system get pods -l svccontroller.k3s.cattle.io/svcname=echo-server \
  -o jsonpath='{.items[*].status.podIP}'); do
  check "the ServiceLB pod $ip forwards to the Service" answers "$(inside "http://$ip/")"
done
# Cilium answers the addresses ServiceLB lists on the Service itself. A
# connection to any other node address on the Service's port, such as the
# loopback address, reaches the host port of the node's ServiceLB pod.
for node in $(k get nodes -o name); do
  node=${node#node/}
  check "port 80 on $node's loopback address reaches the Service" \
    answers "$(docker exec "$node" wget -qO- -T 5 http://127.0.0.1/ 2>&1 || true)"
done

if [ "$KEEP" != "--keep" ]; then "${K3D[@]}" cluster delete "$NAME"; fi
if [ "$fail" != 0 ]; then echo "some checks failed"; exit 1; fi
echo "all checks passed"
