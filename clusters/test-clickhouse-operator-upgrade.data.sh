#!/usr/bin/env bash
# Write or read test data in clusters/test-clickhouse-operator-upgrade.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-clickhouse-operator-upgrade.data.sh write|read <label>
# covers: experimental.clickhouse experimental.clickhouse-cluster experimental.clickhouse-keeper experimental.clickhouse-operator
#
# `write` stores 1000 rows that carry the label in the replicated table
# events.events, through the first replica. On that replica and on the
# single-node server it also stores 1000 rows, each in two versions, in the
# table upgrade_test.kinds, backs the table up, and opens the backup as a
# `Backup` database. The table has a `JSON` column, a `Nested` column with a
# member added later, a text index, and a sampling key.
#
# `read` waits until the operator has reconciled the installation. It counts
# the rows of both tables on both replicas and on the single-node server, and
# the rows of the backup on each server that made one.
set -euo pipefail

count=1000
single=clickhouse-0
pods=(chi-ch-default-0-0-0 chi-ch-default-0-1-0)
sql() { # POD STATEMENTS
  local namespace=analytics-ha secret=ch-credentials password
  if [ "$1" = "$single" ]; then
    namespace=analytics secret=clickhouse-credentials
  fi
  password=$(kubectl -n "$namespace" get secret "$secret" -o json | jq -r '.data.password | @base64d')
  kubectl -n "$namespace" exec "$1" -c clickhouse -- clickhouse-client --password "$password" -n -q "$2"
}

expect() { # POD WHAT WANTED STATEMENTS
  local found
  found=$(sql "$1" "$4")
  echo "$1, $2: ${found//$'\t'/ }, expected $3"
  [ "${found//$'\t'/ }" = "$3" ] || exit 1
}

write_kinds() { # POD LABEL
  sql "$1" "
    CREATE DATABASE IF NOT EXISTS upgrade_test ON CLUSTER '{cluster}' FORMAT Null;
    CREATE TABLE IF NOT EXISTS upgrade_test.kinds ON CLUSTER '{cluster}'
    (label String, id UInt64, version UInt64, body String, doc JSON, n Nested(a UInt64),
     INDEX words body TYPE text(tokenizer = 'splitByNonAlpha'))
    ENGINE = ReplicatedReplacingMergeTree(version)
    ORDER BY (label, id, intHash32(id)) SAMPLE BY intHash32(id) FORMAT Null;
    INSERT INTO upgrade_test.kinds (label, id, version, body, doc, n.a)
    SELECT '$2', number, 2, concat('new word', toString(number)), concat('{\"a\": ', toString(number), '}'), [number]
    FROM numbers($count);
    INSERT INTO upgrade_test.kinds (label, id, version, body, doc, n.a)
    SELECT '$2', number, 1, concat('old word', toString(number)), '{\"a\": \"text\"}', [number]
    FROM numbers($count);
    ALTER TABLE upgrade_test.kinds ON CLUSTER '{cluster}'
    ADD COLUMN IF NOT EXISTS n.c Array(Array(UInt64)) SETTINGS alter_sync = 2 FORMAT Null;"
  if [ "$(sql "$1" "SELECT count() FROM system.databases WHERE name = 'backup_$2'")" = 0 ]; then
    sql "$1" "
      BACKUP TABLE upgrade_test.kinds TO File('upgrade-$2') FORMAT Null;
      CREATE DATABASE backup_$2 ENGINE = Backup('upgrade_test', File('upgrade-$2'));"
  fi
}

case "${1:-} ${2:+label}" in
  "write label")
    sql "${pods[0]}" "INSERT INTO events.events SELECT now(), concat('$2-', toString(number)) FROM numbers($count)"
    write_kinds "${pods[0]}" "$2"
    write_kinds "$single" "$2"
    ;;
  "read label")
    kubectl -n analytics-ha wait clickhouseinstallation/ch --for=jsonpath='{.status.status}'=Completed --timeout=5m
    for pod in "${pods[@]}"; do
      expect "$pod" "rows in events" "$count" "
        SYSTEM SYNC REPLICA events.events;
        SELECT uniqExact(message) FROM events.events WHERE startsWith(message, '$2-')"
    done
    for pod in "${pods[@]}" "$single"; do
      expect "$pod" "newest rows, sum of doc.a, lengths of n.c" "$count $((count * (count - 1) / 2)) $count" "
        SYSTEM SYNC REPLICA upgrade_test.kinds;
        SELECT countIf(version = 2), sum(doc.a::UInt64), sum(length(n.c)) FROM upgrade_test.kinds FINAL WHERE label = '$2'"
      expect "$pod" "ids of one word in the text index" 1 "
        SELECT uniqExact(id) FROM upgrade_test.kinds WHERE label = '$2' AND hasToken(body, 'word7')"
      expect "$pod" "ids found with SAMPLE 1" "$count" "
        SELECT uniqExact(id) FROM upgrade_test.kinds SAMPLE 1 WHERE label = '$2'"
    done
    for pod in "${pods[0]}" "$single"; do
      expect "$pod" "ids in the Backup database" "$count" "
        SELECT uniqExact(id) FROM backup_$2.kinds WHERE label = '$2'"
    done
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
