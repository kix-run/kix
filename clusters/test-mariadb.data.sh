#!/usr/bin/env bash
# Write or read test data in clusters/test-mariadb.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-mariadb.data.sh write|read <label>
# covers: experimental.mariadb-cluster
#
# `write` stores 1000 rows that carry the label in the database `upgrade` of
# `mariadb` and of `mariadb-ha`, through each primary. `read` waits until the
# operator reports both as ready, and counts the rows on each server, so it
# also checks that the replicas have them. It then scrapes each server through
# its metrics exporter, three times at once, as several Prometheus replicas
# can. Every collector must succeed in each scrape.
set -euo pipefail

count=1000
work=$(mktemp -d)
forward=
trap 'kill $forward 2>/dev/null || true; rm -r "$work"' EXIT
sql() { # POD STATEMENT
  kubectl -n data exec "$1" -c mariadb -- \
    mariadb -uroot -proot-dev-password --batch --skip-column-names -e "$2"
}

case "${1:-} ${2:+label}" in
  "write label")
    for cluster in mariadb mariadb-ha; do
      primary=$(kubectl -n data get mariadb "$cluster" -o jsonpath='{.status.currentPrimary}')
      sql "$primary" "CREATE DATABASE IF NOT EXISTS upgrade;
        USE upgrade;
        CREATE TABLE IF NOT EXISTS rows_written (label varchar(32), n int, PRIMARY KEY (label, n));
        INSERT IGNORE INTO rows_written SELECT '$2', seq FROM seq_1_to_$count;"
    done
    ;;
  "read label")
    for cluster in mariadb mariadb-ha; do
      kubectl -n data wait "mariadb/$cluster" --for=condition=Ready --timeout=5m
      for pod in $(kubectl -n data get pods -l "app.kubernetes.io/name=mariadb,app.kubernetes.io/instance=$cluster" -o name | grep -E -- '-[0-9]+$'); do
        found=0
        # A replica can be a moment behind the primary.
        for _ in 1 2 3 4 5 6; do
          found=$(sql "$pod" "SELECT count(*) FROM upgrade.rows_written WHERE label = '$2'" || echo none)
          [ "$found" = "$count" ] && break
          sleep 5
        done
        echo "$pod: $found of $count rows"
        [ "$found" = "$count" ] || exit 1
      done
      kubectl -n data port-forward "deploy/$cluster-exporter" :9104 >"$work/forward.log" &
      forward=$!
      for _ in $(seq 30); do
        port=$(sed -nE 's/^Forwarding from 127.0.0.1:([0-9]+) .*/\1/p' "$work/forward.log")
        [ -n "$port" ] && break
        sleep 1
      done
      for target in $(kubectl -n data get servicemonitor "$cluster" -o jsonpath='{.spec.endpoints[*].params.target[0]}'); do
        url="http://127.0.0.1:$port/probe?target=$target"
        curl -sf --parallel --parallel-immediate \
          -o "$work/1" "$url" -o "$work/2" "$url" -o "$work/3" "$url"
        up=$(cat "$work"/[123] | grep -c '^mysql_up 1$' || true)
        failed=$(cat "$work"/[123] | grep '^mysql_exporter_collector_success.* 0$' || true)
        echo "$target: $up of 3 scrapes, failed collectors: ${failed:-none}"
        [ "$up" = 3 ] && [ -z "$failed" ] || exit 1
      done
      kill $forward
    done
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
