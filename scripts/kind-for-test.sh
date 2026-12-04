#!/usr/bin/env bash
# Create the kind cluster a test cluster needs, and print its deploy command.
#
# Each cluster that deploys to kind has a file beside its definition with
# the same name and the suffix `.kind.json`, such as
# clusters/test-valkey.kind.json. Every field is optional:
#
#   config       the kind Cluster config, passed to kind as it is
#   image        the node image, passed as `kind create cluster --image`
#   env          variables the deploy command needs, such as SOPS_AGE_KEY_FILE
#   deployFlags  more `kix deploy` flags, such as ["--timeout", "20m"]
#   setup        shell commands to run once the cluster exists, such as
#                creating a Secret that Kix does not manage
#   script       the cluster's own scripts/kind-*.sh, which creates the
#                cluster itself. This script then only names it.
#
# `{}` means kind's default cluster works. With no file, nobody has recorded
# how to run the cluster on kind.
#
# usage: scripts/kind-for-test.sh <key> [--name <kind-name>] [--kubeconfig <file>] [--dry-run]
#
#   key         the cluster's key, as `kix deploy` takes it. The file
#               clusters/test-<key>.nix has the key <key>.
#   --name      the kind cluster's name. The default is kix-<key>.
#   --kubeconfig  the kubeconfig kind writes. The default is /tmp/kc-<name>,
#               so the shared ~/.kube/config keeps its current context.
#   --dry-run   print the kind config and the commands, and run nothing.
#
# Exit status: 0 on success, 1 when kind or a setup command fails, 2 on a
# usage error or a cluster with no kind data, 3 when the cluster has its own
# script.
set -euo pipefail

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
    -*) echo "kind-for-test: unknown option '$1'." >&2; usage ;;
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
    echo "kind-for-test: no cluster has the key '$key'. Run 'nix run .#kix -- list clusters' to see the keys." >&2
    exit 2
  fi
fi
data="${def%.nix}.kind.json"
if [ ! -f "$data" ]; then
  echo "kind-for-test: $data does not exist, so nobody has recorded how to run '$key' on kind. Read the header of $def." >&2
  exit 2
fi

script=$(jq -r '.script // empty' "$data")
if [ -n "$script" ]; then
  echo "kind-for-test: '$key' creates and tests its own kind cluster. Run $script, and read its header for its options." >&2
  exit 3
fi

config=$(mktemp -t "kind-$name.XXXXXX.json")
trap 'rm -f "$config"' EXIT
jq '.config // {kind: "Cluster", apiVersion: "kind.x-k8s.io/v1alpha4"}' "$data" >"$config"
image=$(jq -r '.image // empty' "$data")
mapfile -t setup < <(jq -r '.setup // [] | .[]' "$data")
mapfile -t env < <(jq -r '.env // {} | to_entries[] | "\(.key)=\(.value)"' "$data")
mapfile -t flags < <(jq -r '.deployFlags // [] | .[]' "$data")

create=(kind create cluster --name "$name" --kubeconfig "$kubeconfig" --config "$config")
[ -z "$image" ] || create+=(--image "$image")
deploy=("${env[@]}" "KUBECONFIG=$kubeconfig" nix run .#kix -- deploy "$key" --context "kind-$name" -y "${flags[@]}")

if [ "$dry" = 1 ]; then
  echo "# $data: kind config"
  cat "$config"
  echo "# create"
  echo "${create[*]}"
  for cmd in "${setup[@]}"; do echo "KUBECONFIG=$kubeconfig $cmd"; done
else
  "${create[@]}"
  for cmd in "${setup[@]}"; do
    echo "+ $cmd"
    KUBECONFIG="$kubeconfig" bash -c "$cmd"
  done
fi
echo "# deploy"
echo "${deploy[*]}"
