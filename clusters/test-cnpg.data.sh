#!/usr/bin/env bash
# Write or read test data in clusters/test-cnpg.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-cnpg.data.sh write|read <label>
# covers: stable.cnpg-cluster
#
# `write` stores 1000 rows that carry the label in the `app` database of `pg`
# and of `pg-replicated`, through each primary. `read` waits until the
# operator reports both clusters healthy, and counts the rows on each
# instance, so it also checks that the replica has them.
set -euo pipefail

count=1000
table=upgrade_check
sql() { # POD STATEMENT
  kubectl -n data exec "$1" -c postgres -- psql -v ON_ERROR_STOP=1 -At -d app -c "$2"
}

case "${1:-} ${2:+label}" in
  "write label")
    for cluster in pg pg-replicated; do
      primary=$(kubectl -n data get cluster.postgresql.cnpg.io "$cluster" -o jsonpath='{.status.currentPrimary}')
      sql "$primary" "CREATE TABLE IF NOT EXISTS $table (label text, n integer, PRIMARY KEY (label, n))"
      sql "$primary" "INSERT INTO $table SELECT '$2', generate_series(1, $count) ON CONFLICT DO NOTHING"
    done
    ;;
  "read label")
    for cluster in pg pg-replicated; do
      kubectl -n data wait "cluster.postgresql.cnpg.io/$cluster" --for=condition=Ready --timeout=5m
      pods=$(kubectl -n data get pods -l "cnpg.io/cluster=$cluster,cnpg.io/podRole=instance" -o name)
      [ -n "$pods" ] || { echo "$cluster has no instance"; exit 1; }
      for pod in $pods; do
        found=0
        # A replica can be a moment behind the primary.
        for _ in 1 2 3 4 5 6; do
          found=$(sql "$pod" "SELECT count(*) FROM $table WHERE label = '$2'")
          [ "$found" = "$count" ] && break
          sleep 5
        done
        echo "$pod: $found of $count rows"
        [ "$found" = "$count" ] || exit 1
      done
    done
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
