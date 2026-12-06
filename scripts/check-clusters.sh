#!/usr/bin/env bash
# Run `kix check` on several clusters of the project in the current
# directory, and write one log per cluster.
#
# usage: scripts/check-clusters.sh [-j N] <out-dir> [<cluster>...]
#
#   scripts/check-clusters.sh -j 4 /tmp/checks
#   scripts/check-clusters.sh /tmp/checks homelab-kind minimal
#
# With no cluster names, it checks every cluster `kix list clusters` prints.
# `-j N` runs N checks at a time (default 1). The script creates <out-dir>,
# which must not exist yet or be empty, and writes <out-dir>/<cluster>.log.
# It prints the clusters that failed and exits 1 if any did.
#
# KIX names the `kix` command to run. Without it, a project whose `kix.toml`
# sets `library = "self"` (the Kix repository) builds its own `kix` once, and
# any other project runs `kix` on PATH, as scripts/kix-manifests.sh does.

set -euo pipefail

usage() {
  sed -n '5,8p' "$0" >&2
  exit 2
}

jobs=1
while getopts "j:h" opt; do
  case "$opt" in
    j) jobs="$OPTARG" ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -ge 1 ]] || usage
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || {
  echo "check-clusters: -j takes a whole number of 1 or more, not '$jobs'." >&2
  exit 2
}

out="$1"
shift
if [[ -e "$out" && -n "$(ls -A "$out")" ]]; then
  echo "check-clusters: $out is not empty. Pass a new folder for the logs." >&2
  exit 2
fi
mkdir -p "$out"

if [[ -n "${KIX:-}" ]]; then
  kix=("$KIX")
elif grep -Eqs '^[[:space:]]*library[[:space:]]*=[[:space:]]*"self"' kix.toml; then
  # Build once, so parallel checks do not each start `nix run`.
  built="$(nix build --no-link --print-out-paths \
    --extra-experimental-features 'nix-command flakes pipe-operators' .#kix)"
  kix=("$built/bin/kix")
else
  kix=(kix)
fi

if [[ $# -gt 0 ]]; then
  clusters=("$@")
else
  mapfile -t clusters < <("${kix[@]}" --quiet list clusters -o json | jq -r '.[]')
fi

check() {
  local status=0
  "${kix[@]}" check "$1" >"$out/$1.log" 2>&1 || status=$?
  echo "$status" >"$out/$1.status"
}

for cluster in "${clusters[@]}"; do
  while [[ "$(jobs -rp | wc -l)" -ge "$jobs" ]]; do
    wait -n || true
  done
  echo "checking $cluster" >&2
  check "$cluster" &
done
wait

failed=()
for cluster in "${clusters[@]}"; do
  if [[ "$(cat "$out/$cluster.status")" != 0 ]]; then
    failed+=("$cluster")
  fi
done

echo "checked ${#clusters[@]} clusters, logs in $out" >&2
if [[ ${#failed[@]} -gt 0 ]]; then
  echo "failed:" >&2
  printf '  %s\n' "${failed[@]}" >&2
  exit 1
fi
