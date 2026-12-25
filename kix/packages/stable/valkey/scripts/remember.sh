#!/bin/sh
# Saves what Sentinel knows of the primary to the data volume. Sentinel runs
# it as its client-reconfig-script, on every pod, each time the primary moves,
# after it has written the change to its own config. It runs a script that
# exits 1 again.
. /opt/valkey/lib.sh

grep -E '^sentinel (monitor|config-epoch|leader-epoch|current-epoch) ' \
    /sentinel/sentinel.conf >"$STATE.tmp" &&
    mv "$STATE.tmp" "$STATE" || exit 1
