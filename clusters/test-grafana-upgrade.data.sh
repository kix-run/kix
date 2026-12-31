#!/usr/bin/env bash
# Write or read test data in clusters/test-grafana-upgrade.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-grafana-upgrade.data.sh write|read <label>
# covers: stable.grafana
#
# `write` creates a folder through Grafana's API, which is stored in its
# database, and a ConfigMap with a dashboard and one with a data source, which
# the sidecars load. `read` waits until Grafana serves all three. It then
# changes the title of the dashboard and the address of the data source in the
# ConfigMaps, and waits until Grafana serves the new ones. Last, it creates a
# second dashboard, waits for it, deletes its ConfigMap, and waits until
# Grafana no longer serves it.
set -euo pipefail

ns=monitoring-system
pod() { kubectl -n $ns get pod -l app.kubernetes.io/instance=grafana -o jsonpath='{.items[0].metadata.name}'; }

api() { # PATH [CURL ARGUMENTS...]
  local path=$1
  shift
  kubectl -n $ns exec "$(pod)" -c grafana -- \
    curl -s -u admin:test-only -H 'Content-Type: application/json' "$@" "http://127.0.0.1:3000/api/$path"
}

dashboard() { # NAME TITLE
  kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: $1
  namespace: $ns
  labels: { grafana_dashboard: "1" }
data:
  $1.json: '{"uid": "$1", "title": "$2", "panels": [], "schemaVersion": 41}'
EOF
}

datasource() { # NAME URL
  kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: $1
  namespace: $ns
  labels: { grafana_datasource: "1" }
data:
  $1.yaml: |
    apiVersion: 1
    datasources:
      - { name: $1, uid: $1, type: prometheus, access: proxy, url: "$2" }
EOF
}

expect() { # WANTED PATH JQ-FILTER
  local got
  for _ in $(seq 40); do
    got=$(api "$2" | jq -r "$3") || got=
    if [ "$got" = "$1" ]; then
      echo "$2: $got"
      return
    fi
    sleep 3
  done
  echo "$2: got '$got', wanted '$1'"
  exit 1
}

case "${1:-} ${2:+label}" in
  "write label")
    api folders -X POST -d "{\"uid\": \"folder-$2\", \"title\": \"folder-$2\"}"
    dashboard "dashboard-$2" first
    datasource "datasource-$2" http://first.example:9090
    ;;
  "read label")
    now=$(date +%s)
    expect "folder-$2" "folders/folder-$2" .title
    expect "dashboard-$2" "dashboards/uid/dashboard-$2" .dashboard.uid
    expect "datasource-$2" "datasources/uid/datasource-$2" .name
    dashboard "dashboard-$2" "changed-$now"
    datasource "datasource-$2" "http://changed-$now.example:9090"
    expect "changed-$now" "dashboards/uid/dashboard-$2" .dashboard.title
    expect "http://changed-$now.example:9090" "datasources/uid/datasource-$2" .url
    dashboard "short-$2" "short-$now"
    expect "short-$now" "dashboards/uid/short-$2" .dashboard.title
    kubectl -n $ns delete configmap "short-$2"
    expect null "dashboards/uid/short-$2" .dashboard.title
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
