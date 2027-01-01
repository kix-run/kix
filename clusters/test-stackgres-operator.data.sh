#!/usr/bin/env bash
# Write or read test data in clusters/test-stackgres-operator.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-stackgres-operator.data.sh write|read <label>
# covers: experimental.stackgres-cluster
#
# `write` stores 1000 rows that carry the label in `pg` and in `pg14`, through
# each primary. The rows of `pg` hold a value of the `vector` extension.
# It also stores when PostgreSQL started on each instance, and its version.
# `read` counts the rows on every instance, so it also checks that the replica
# of `pg14` has them. It fails when PostgreSQL has started again or has another
# version, because an update of the operator alone must not restart a database.
# It then checks that `pg` runs with the settings of its
# SGPostgresConfig, and that it answers through PgBouncer in the pool mode of
# its SGPoolingConfig.
set -euo pipefail

count=1000
table=upgrade_check
server="date_trunc('second', pg_postmaster_start_time()) || ', PostgreSQL ' || current_setting('server_version')"
psql_in() { # POD ARGUMENTS...
  local pod=$1
  shift
  kubectl -n data exec "$pod" -c postgres-util -- psql -v ON_ERROR_STOP=1 -qAt "$@"
}
pods_of() { # CLUSTER [LABEL...]
  kubectl -n data get pods -o name \
    -l "app=StackGresCluster,stackgres.io/cluster-name=$1,stackgres.io/cluster=true${2:+,$2}"
}
same() { # WHAT FOUND WANTED
  echo "$1: $2"
  [ "$2" = "$3" ] || { echo "$1 must be $3"; exit 1; }
}

case "${1:-} ${2:+label}" in
  "write label")
    for cluster in pg pg14; do
      primary=$(pods_of "$cluster" role=primary)
      [ -n "$primary" ] || { echo "$cluster has no primary"; exit 1; }
      type=text value="'x' || n"
      if [ "$cluster" = pg ]; then
        psql_in "$primary" -c 'CREATE EXTENSION IF NOT EXISTS vector'
        type='vector(3)' value="('[' || n || ',1,2]')::vector"
      fi
      psql_in "$primary" -c "CREATE TABLE IF NOT EXISTS $table (label text, n integer, value $type, PRIMARY KEY (label, n))"
      psql_in "$primary" -c "INSERT INTO $table SELECT '$2', n, $value FROM generate_series(1, $count) n ON CONFLICT DO NOTHING"
      psql_in "$primary" -c 'CREATE TABLE IF NOT EXISTS upgrade_server (pod text PRIMARY KEY, server text)'
      for pod in $(pods_of "$cluster"); do
        started=$(psql_in "$pod" -c "SELECT $server")
        psql_in "$primary" -c "INSERT INTO upgrade_server VALUES ('$pod', '$started') ON CONFLICT DO NOTHING"
      done
    done
    ;;
  "read label")
    for cluster in pg pg14; do
      pods=$(pods_of "$cluster")
      [ -n "$pods" ] || { echo "$cluster has no instance"; exit 1; }
      right="value = 'x' || n"
      # Row n is at distance n from [0,1,2].
      [ "$cluster" = pg ] && right="round((value <-> '[0,1,2]')::numeric) = n"
      for pod in $pods; do
        found=0
        # A replica can be a moment behind the primary.
        for _ in 1 2 3 4 5 6; do
          found=$(psql_in "$pod" -c "SELECT count(*) FROM $table WHERE label = '$2' AND $right") || found=0
          [ "$found" = "$count" ] && break
          sleep 5
        done
        echo "$pod: $found of $count rows"
        [ "$found" = "$count" ] || exit 1
        same "$pod started" "$(psql_in "$pod" -c "SELECT $server")" \
          "$(psql_in "$pod" -c "SELECT server FROM upgrade_server WHERE pod = '$pod'")"
      done
    done
    primary=$(pods_of pg role=primary)
    same work_mem "$(psql_in "$primary" -c 'SHOW work_mem')" 7MB
    same max_connections "$(psql_in "$primary" -c 'SHOW max_connections')" 120
    same pool_mode "$(psql_in "$primary" -p 6432 -U pgbouncer pgbouncer -c 'SHOW CONFIG' | grep '^pool_mode|' | cut -d'|' -f2)" transaction
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
