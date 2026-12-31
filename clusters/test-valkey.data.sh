#!/usr/bin/env bash
# Write or read test data in clusters/test-valkey.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-valkey.data.sh write|read <label>
# covers: stable.valkey
#
# `write` stores 1000 keys that carry the label in `standalone` and in the
# primary of `sentinel`. `read` counts them in `standalone` and in each pod of
# `sentinel`, so it also checks that the replicas have them.
set -euo pipefail

count=1000
valkey() { # POD ARGUMENTS...
  local pod=$1
  shift
  kubectl -n cache exec "$pod" -c valkey -- valkey-cli "$@"
}
sentinels=(sentinel-0 sentinel-1 sentinel-2)

case "${1:-} ${2:+label}" in
  "write label")
    primary=
    for pod in "${sentinels[@]}"; do
      if valkey "$pod" INFO replication | grep -q '^role:master'; then primary=$pod; fi
    done
    [ -n "$primary" ] || { echo "no pod of sentinel is the primary"; exit 1; }
    for pod in standalone-0 "$primary"; do
      valkey "$pod" EVAL \
        'for i = 1, tonumber(ARGV[2]) do redis.call("SET", "upgrade:" .. ARGV[1] .. ":" .. i, ARGV[1] .. i) end return "OK"' \
        0 "$2" "$count" | grep -x OK
    done
    # Return when both replicas have the writes.
    [ "$(valkey "$primary" WAIT 2 20000)" -ge 2 ] || { echo "a replica did not take the writes"; exit 1; }
    ;;
  "read label")
    for pod in standalone-0 "${sentinels[@]}"; do
      found=$(valkey "$pod" EVAL_RO \
        'local n = 0 for i = 1, tonumber(ARGV[2]) do if redis.call("GET", "upgrade:" .. ARGV[1] .. ":" .. i) == ARGV[1] .. i then n = n + 1 end end return n' \
        0 "$2" "$count")
      echo "$pod: $found of $count keys"
      [ "$found" = "$count" ] || exit 1
    done
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
