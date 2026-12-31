#!/usr/bin/env bash
# Write or read test data in clusters/test-plausible-replicated.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-plausible-replicated.data.sh write|read <label>
# covers: experimental.clickhouse-database experimental.cnpg-database experimental.plausible
#
# `write` adds a public site named after the label to Plausible's database and
# sends Plausible 200 pageviews, 10 from each of 20 visitors.
#
# `read` counts the site's pageviews on both ClickHouse replicas. It then asks
# Plausible for the site's visitors and pageviews, as its dashboard does.
set -euo pipefail

action=$1 site=$2.example
views=200 visitors=20
port=18090
agent="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"

kubectl -n analytics rollout status deployment/plausible --timeout=5m >/dev/null
kubectl -n analytics port-forward deployment/plausible "$port:8000" >/dev/null 2>&1 &
forward=$!
trap 'kill "$forward" 2>/dev/null || true' EXIT
for _ in $(seq 60); do
  curl -sf -o /dev/null "http://localhost:$port/api/health" && break
  sleep 2
done

postgres() { # STATEMENT
  local primary
  primary=$(kubectl -n analytics get pods -l cnpg.io/instanceRole=primary -o json | jq -r '.items[0].metadata.name')
  kubectl -n analytics exec "$primary" -c postgres -- psql -d plausible-db -At -v ON_ERROR_STOP=1 -c "$1"
}

clickhouse() { # REPLICA STATEMENT
  local password
  password=$(kubectl -n events get secret clickhouse-credentials -o json | jq -r '.data.password | @base64d')
  kubectl -n events exec "chi-clickhouse-default-0-$1-0" -c clickhouse -- clickhouse-client --password "$password" -q "$2"
}

# Print the response headers of one pageview.
send() { # VISITOR PAGE
  curl -sf -o /dev/null -D - "http://localhost:$port/api/event" \
    -H "User-Agent: $agent" -H "X-Forwarded-For: 81.2.69.$1" -H 'Content-Type: application/json' \
    -d "{\"name\":\"pageview\",\"url\":\"https://$site/page-$2\",\"domain\":\"$site\"}"
}

id() { postgres "SELECT id FROM sites WHERE domain = '$site'"; }
count() { # REPLICA
  clickhouse "$1" "SELECT count(), uniqExact(user_id) FROM analytics_plausible_events.events_v2 WHERE site_id = $(id) AND name = 'pageview'" | tr '\t' ' '
}

if [ "$action" = write ]; then
  if [ -z "$(id)" ]; then
    postgres "WITH team AS (INSERT INTO teams (name, inserted_at, updated_at) VALUES ('$site', now(), now()) RETURNING id)
      INSERT INTO sites (domain, timezone, public, team_id, native_stats_start_at, inserted_at, updated_at)
      SELECT '$site', 'Etc/UTC', true, id, now() - interval '1 day', now(), now() FROM team" >/dev/null
  fi
  before=$(count 0)
  if [ "$before" != "0 0" ]; then
    echo "$site already has pageviews: $before"
    exit 0
  fi
  # Plausible drops events until it has read the new site from its database.
  for _ in $(seq 60); do
    send 1 1 | grep -qi '^x-plausible-dropped' || break
    sleep 5
  done
  for visitor in $(seq "$visitors"); do
    for page in $(seq $((views / visitors))); do
      [ "$visitor-$page" = 1-1 ] || send "$visitor" "$page" >/dev/null
    done
  done
  echo "sent $views pageviews for $site"
fi

for replica in 0 1; do
  for _ in $(seq 30); do
    found=$(count "$replica")
    [ "$found" = "$views $visitors" ] && break
    sleep 2
  done
  echo "replica $replica: $found pageviews and visitors, expected $views $visitors"
  [ "$found" = "$views $visitors" ] || exit 1
done

stats() { curl -sf "http://localhost:$port/api/stats/$site/$1?period=all&limit=100"; }
expect() { # WHAT WANTED FOUND
  echo "Plausible, $1: $3, expected $2"
  [ "$3" = "$2" ] || exit 1
}
expect "visitors and pageviews" "$visitors $views" "$(stats top-stats | jq -r '[.top_stats[] | select(.name == "Unique visitors" or .name == "Total pageviews") | .value] | join(" ")')"
expect "pages" $((views / visitors)) "$(stats pages | jq '.results | length')"
expect "countries" GB "$(stats countries | jq -r '[.results[].code] | join(" ")')"
