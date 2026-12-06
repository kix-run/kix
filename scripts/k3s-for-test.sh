#!/usr/bin/env bash
# Create the k3s cluster a test cluster needs, and print its deploy command.
#
# The cluster runs k3s in Docker through k3d. Each cluster that deploys to
# k3s has a file beside its definition with the same name and the suffix
# `.k3s.json`, such as clusters/test-k3s-cilium.k3s.json. Every field is
# optional:
#
#   image        the k3s node image. The default is in K3S_IMAGE below.
#   agents       how many agent (worker) nodes to add to the one server.
#                The default is 0.
#   k3sArgs      flags for the k3s server, such as "--flannel-backend=none"
#   env          variables the deploy command needs, such as SOPS_AGE_KEY_FILE
#   deployFlags  more `kix deploy` flags, such as ["--timeout", "20m"]
#   setup        shell commands to run once the cluster exists, such as
#                creating a Secret that Kix does not manage
#   script       the cluster's own scripts/k3s-*.sh, which creates the
#                cluster itself. This script then only names it.
#
# `{}` means k3s's default cluster works. With no file, nobody has recorded
# how to run the cluster on k3s.
#
# k3d is taken from PATH, or else from nixpkgs with `nix shell`.
#
# usage: scripts/k3s-for-test.sh <key> [--name <k3d-name>] [--kubeconfig <file>] [--dry-run]
#
#   key         the cluster's key, as `kix deploy` takes it. The file
#               clusters/test-<key>.nix has the key <key>.
#   --name      the k3d cluster's name. The default is kix-<key>. The
#               kubeconfig context is k3d-<name>.
#   --kubeconfig  the kubeconfig this script writes. The default is
#               /tmp/kc-<name>, so the shared ~/.kube/config keeps its
#               current context.
#   --dry-run   print the commands, and run nothing.
#
# Exit status: 0 on success, 1 when k3d or a setup command fails, 2 on a
# usage error or a cluster with no k3s data, 3 when the cluster has its own
# script.
set -euo pipefail

# Move with the newest Kubernetes minor that k3s and the packages support.
K3S_IMAGE=rancher/k3s:v1.35.1-k3s1

usage() {
  sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//' >&2
  exit 2
}

key="" name="" kubeconfig="" dry=0
while [ $# -gt 0 ]; do
  case "$1" in
    --name) name="${2:?}"; shift 2 ;;
    --kubeconfig) kubeconfig="${2:?}"; shift 2 ;;
    --dry-run) dry=1; shift ;;
    -h | --help) usage ;;
    -*) echo "k3s-for-test: unknown option '$1'." >&2; usage ;;
    *) [ -z "$key" ] || usage; key="$1"; shift ;;
  esac
done
[ -n "$key" ] || usage

cd "$(git rev-parse --show-toplevel)"
name="${name:-kix-$key}"
kubeconfig="${kubeconfig:-/tmp/kc-$name}"

# A file clusters/test-<key>.nix registers itself. flake.nix lists every
# other cluster on one line, `<key> = ./clusters/<path>.nix;`.
if [ -f "clusters/test-$key.nix" ]; then
  def="clusters/test-$key.nix"
else
  def=$(sed -nE "s|^ *$key = \./(clusters/.*\.nix);.*|\1|p" flake.nix | head -1)
  if [ -z "$def" ]; then
    echo "k3s-for-test: no cluster has the key '$key'. Run 'nix run .#kix -- list clusters' to see the keys." >&2
    exit 2
  fi
fi
data="${def%.nix}.k3s.json"
if [ ! -f "$data" ]; then
  echo "k3s-for-test: $data does not exist, so nobody has recorded how to run '$key' on k3s. Read the header of $def." >&2
  exit 2
fi

script=$(jq -r '.script // empty' "$data")
if [ -n "$script" ]; then
  echo "k3s-for-test: '$key' creates and tests its own k3s cluster. Run $script, and read its header for its options." >&2
  exit 3
fi

image=$(jq -r ".image // \"$K3S_IMAGE\"" "$data")
agents=$(jq -r '.agents // 0' "$data")
mapfile -t k3sArgs < <(jq -r '.k3sArgs // [] | .[]' "$data")
mapfile -t setup < <(jq -r '.setup // [] | .[]' "$data")
mapfile -t env < <(jq -r '.env // {} | to_entries[] | "\(.key)=\(.value)"' "$data")
mapfile -t flags < <(jq -r '.deployFlags // [] | .[]' "$data")

if command -v k3d >/dev/null; then
  k3d=(k3d)
else
  k3d=(nix --extra-experimental-features "nix-command flakes" shell nixpkgs#k3d -c k3d)
fi

# No k3d load balancer container: ServiceLB answers on the node addresses.
# k3d would otherwise add its context to ~/.kube/config and switch to it.
create=("${k3d[@]}" cluster create "$name" --image "$image" --agents "$agents" --no-lb
  --kubeconfig-update-default=false --kubeconfig-switch-context=false --wait --timeout 300s)
for arg in "${k3sArgs[@]}"; do create+=(--k3s-arg "$arg@server:*"); done
deploy=("${env[@]}" "KUBECONFIG=$kubeconfig" nix run .#kix -- deploy "$key" --context "k3d-$name" -y "${flags[@]}")

if [ "$dry" = 1 ]; then
  echo "# create"
  echo "${create[*]}"
  echo "${k3d[*]} kubeconfig get $name > $kubeconfig"
  for cmd in "${setup[@]}"; do echo "KUBECONFIG=$kubeconfig $cmd"; done
else
  "${create[@]}"
  "${k3d[@]}" kubeconfig get "$name" >"$kubeconfig"
  for cmd in "${setup[@]}"; do
    echo "+ $cmd"
    KUBECONFIG="$kubeconfig" bash -c "$cmd"
  done
fi
echo "# deploy"
echo "${deploy[*]}"
echo "# delete"
echo "${k3d[*]} cluster delete $name"
