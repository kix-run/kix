#!/usr/bin/env bash
# Write or read test data in clusters/test-caddy.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-caddy.data.sh write|read <label>
# covers: experimental.caddy
#
# Caddy keeps its local certificate authority and the certificates it issued in
# /data. `write` stores a copy of the authority's certificate, named after the
# label, beside them. `read` opens the site and accepts only a certificate from
# the authority in that copy, so it fails when Caddy made a new authority.
set -euo pipefail

caddy() { kubectl -n edge exec deploy/caddy -c caddy -- "$@"; }
root=/data/caddy/pki/authorities/local/root.crt

case "${1:-} ${2:+label}" in
  "write label")
    caddy cp "$root" "/data/upgrade-$2.crt"
    ;;
  "read label")
    dir=$(mktemp -d)
    kubectl -n edge port-forward deploy/caddy :443 >"$dir/port" &
    forward=$!
    trap 'kill "$forward"; rm -r "$dir"' EXIT
    caddy cat "/data/upgrade-$2.crt" >"$dir/root.crt"
    for _ in $(seq 20); do
      port=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\).*/\1/p' "$dir/port")
      [ -z "$port" ] || break
      sleep 1
    done
    answer=$(curl -sS --max-time 30 --cacert "$dir/root.crt" \
      --resolve "caddy.test:$port:127.0.0.1" "https://caddy.test:$port/")
    echo "$answer"
    [[ "$answer" == "hello from "* ]]
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
