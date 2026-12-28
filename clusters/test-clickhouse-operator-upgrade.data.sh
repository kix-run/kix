#!/usr/bin/env bash
# Write or read test data in clusters/test-clickhouse-operator-upgrade.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-clickhouse-operator-upgrade.data.sh write|read <label>
#
# `write` stores 1000 rows that carry the label in the replicated table
# events.events, through the first replica. `read` waits until the operator
# has reconciled the installation, and counts the rows on both replicas.
set -euo pipefail

count=1000
pods=(chi-ch-default-0-0-0 chi-ch-default-0-1-0)
password=$(kubectl -n analytics-ha get secret ch-credentials -o json | jq -r '.data.password | @base64d')
sql() { # POD STATEMENT
  kubectl -n analytics-ha exec "$1" -c clickhouse -- clickhouse-client --password "$password" -q "$2"
}

case "${1:-} ${2:+label}" in
  "write label")
    sql "${pods[0]}" "INSERT INTO events.events SELECT now(), concat('$2-', toString(number)) FROM numbers($count)"
    ;;
  "read label")
    kubectl -n analytics-ha wait clickhouseinstallation/ch --for=jsonpath='{.status.status}'=Completed --timeout=5m
    for pod in "${pods[@]}"; do
      sql "$pod" "SYSTEM SYNC REPLICA events.events"
      found=$(sql "$pod" "SELECT uniqExact(message) FROM events.events WHERE startsWith(message, '$2-')")
      echo "$pod: $found of $count rows"
      [ "$found" = "$count" ] || exit 1
    done
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
