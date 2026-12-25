#!/bin/sh
# Writes the runtime valkey.conf and starts valkey-server on it. The
# password goes into the file, not argv, because /proc/<pid>/cmdline is
# readable by every process in the container. REDISCLI_AUTH holds it.
set -eu
. /opt/valkey/lib.sh

if [ -z "$REDISCLI_AUTH" ]; then
    echo "valkey: key password of the valkeyPassword secret is empty; set a password" >&2
    exit 1
fi
# An empty second password would let clients in with an empty one.
if [ "${SECOND_PASSWORD-unset}" = "" ]; then
    echo "valkey: key second-password of the valkeyPassword secret is empty; set a password, or remove the key" >&2
    exit 1
fi
if [ "$SENTINEL_ENABLED" = yes ]; then
    echo "valkey: waiting until the Sentinels settle which pod is the primary" >&2
    touch "$WAITING"
    # The shell is process 1, which ignores a signal it sets no trap for.
    trap 'exit 143' TERM
    until primary=$(settled_primary); do
        sleep 1
    done
    rm "$WAITING"
    # shellcheck disable=SC2086 # split "epoch host port"
    set -- $primary
fi
password=$(conf_quote "$REDISCLI_AUTH")
conf=/run/valkey/valkey.conf
umask 077
{
    echo "include /opt/valkey/valkey.conf"
    echo "port $VALKEY_PORT"
    echo "dir /data"
    echo "user default on $(password_rules "$REDISCLI_AUTH")~* &* +@all"
    printf 'primaryauth %s\n' "$password"
    if [ "$SENTINEL_ENABLED" = yes ]; then
        echo "replica-announce-ip $SELF"
        echo "replica-announce-port $VALKEY_PORT"
        if [ "$2" = "$SELF" ]; then
            echo "valkey: starting as the primary" >&2
        else
            echo "valkey: starting as a replica of $2:$3" >&2
            echo "replicaof $2 $3"
            echo "replica-priority 0"
        fi
    fi
} >"$conf.tmp"
mv "$conf.tmp" "$conf"
if [ "$SENTINEL_ENABLED" = yes ]; then
    allow_promotion &
fi
exec valkey-server "$conf"
