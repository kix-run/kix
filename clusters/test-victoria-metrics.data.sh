#!/usr/bin/env bash
# Write or read test data in clusters/test-victoria-metrics.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-victoria-metrics.data.sh write|read <label>
# covers: stable.victoria-metrics-alert
#
# The data is what the Alertmanager pair keeps: silences, and the record of
# the notifications it sent. `write` creates a silence for the label and sends
# two alerts to both replicas, one that the silence covers and one that it does
# not. `read` sends the same alerts again, as vmalert does after a restart of
# Alertmanager. The silence must be active in both replicas, and
# `alert-receiver` must have got the alert without a silence exactly once and
# the other one never. `read` also checks that the two UpgradeTest rules
# arrived as a group for each severity.
set -euo pipefail

ns=monitoring-system
replicas=(vmalertmanager-vm-alert-0 vmalertmanager-vm-alert-1)

api() { # POD PATH [BODY]
  if [ $# -gt 2 ]; then
    kubectl -n $ns exec "$1" -c alertmanager -- \
      wget -qO- --header 'Content-Type: application/json' --post-data "$3" "http://127.0.0.1:9093/api/v2/$2"
  else
    kubectl -n $ns exec "$1" -c alertmanager -- wget -qO- "http://127.0.0.1:9093/api/v2/$2"
  fi
}

send() { # LABEL
  local pod alerts
  # An end far away keeps Alertmanager from resolving the alerts. The label is
  # part of the name, so that each alert is a group of its own.
  alerts=$(jq -nc --arg label "$1" --arg end "$(date -u -d '+1 day' +%FT%TZ)" \
    '["Silenced", "Sent"] | map({labels: {alertname: ("Data" + . + "-" + $label), severity: "warning", namespace: "upgrade-test"}, endsAt: $end})')
  for pod in "${replicas[@]}"; do api "$pod" alerts "$alerts"; done
  # The second replica waits 15 seconds for the first one before it sends.
  sleep 45
}

received() { # JQ-FILTER
  kubectl -n $ns logs deploy/alert-receiver --tail=-1 | jq -s "map(select($1)) | length"
}

case "${1:-} ${2:+label}" in
  "write label")
    api "${replicas[0]}" silences "$(jq -nc --arg label "$2" \
      --arg start "$(date -u +%FT%TZ)" --arg end "$(date -u -d '+1 day' +%FT%TZ)" \
      '{matchers: [{name: "alertname", value: ("DataSilenced-" + $label), isRegex: false, isEqual: true}], startsAt: $start, endsAt: $end, createdBy: "test", comment: $label}')"
    echo
    sleep 5
    send "$2"
    ;;
  "read label")
    send "$2"
    for pod in "${replicas[@]}"; do
      active=$(api "$pod" silences | jq --arg label "$2" \
        'map(select(.comment == $label and .status.state == "active")) | length')
      state=$(api "$pod" alerts | jq -r --arg label "$2" \
        '.[] | select(.labels.alertname == ("DataSilenced-" + $label)) | .status.state')
      echo "$pod: $active silences, the silenced alert is $state"
      [ "$active" -ge 1 ] && [ "$state" = suppressed ] || exit 1
    done
    sent=$(received ".labels.alertname == \"DataSent-$2\"")
    silenced=$(received ".labels.alertname == \"DataSilenced-$2\"")
    echo "alert-receiver: DataSent $sent times, DataSilenced $silenced times"
    [ "$sent" = 1 ] && [ "$silenced" = 0 ] || exit 1
    for severity in warning critical; do
      groups=$(received ".group == {alertname: \"UpgradeTest\", namespace: \"upgrade-test\", severity: \"$severity\"}")
      echo "alert-receiver: UpgradeTest $severity $groups times"
      [ "$groups" -ge 1 ] || exit 1
    done
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
