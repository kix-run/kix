#!/bin/sh
# Writes sentinel.conf into the writable /sentinel volume (Sentinel rewrites
# its own config as state changes) and starts Sentinel on it.
#
# Sentinel's default user may read Sentinel's state (the primary, its
# replicas, and the other Sentinels) and nothing else, so a client that
# reaches port 26379 without the password can discover the primary but
# cannot reconfigure Sentinel. Client libraries ask in different ways:
# redis-py lists every primary with SENTINEL MASTERS, others ask for one
# address. The sentinel-admin user, with the instance password, runs every
# command; the Sentinels use it with each other and the preStop hook uses
# it to fail over.
set -eu
. /opt/valkey/lib.sh

# The shell is process 1, which ignores a signal it sets no trap for.
trap 'exit 143' TERM
# When this pod was the primary, the other Sentinels may be promoting another
# one. Started before they are done, this Sentinel would send the replicas back
# to this pod. It starts at once when they need its vote.
while ! primary=$(settled_primary); do
    if is_primary || ! can_promote_without_this "$(ask_sentinels)"; then
        primary=$(ask_sentinels | newest_primary)
        break
    fi
    sleep 1
done
# shellcheck disable=SC2086 # split "epoch host port"
set -- $primary
primary_epoch=$1
primary_host=$2
primary_port=$3
echo "sentinel: monitoring $primary_host:$primary_port, epoch $primary_epoch" >&2

password=$(conf_quote "$VALKEY_PASSWORD")
password_hash=$(printf '%s' "$VALKEY_PASSWORD" | sha256sum | cut -d ' ' -f 1)
# The Sentinel ID of pod N. It comes from the pod's name, so a restarted
# Sentinel keeps it and its peers do not count it twice.
sentinel_id() {
    printf '%s' "${POD_NAME%-*}-$1" | sha1sum | cut -d ' ' -f 1
}

rm -f /sentinel/joined
conf=/sentinel/sentinel.conf
umask 077
{
    echo "port $SENTINEL_PORT"
    echo "dir /sentinel"
    echo "sentinel resolve-hostnames yes"
    echo "sentinel announce-hostnames yes"
    echo "sentinel announce-ip $SELF"
    echo "sentinel announce-port $SENTINEL_PORT"
    echo "sentinel myid $(sentinel_id "$ordinal")"
    echo "user default on nopass allchannels -@all +ping +auth +hello +client|setname +client|getname +client|setinfo +role +info +subscribe +psubscribe +unsubscribe +punsubscribe +sentinel|get-primary-addr-by-name +sentinel|get-master-addr-by-name +sentinel|primaries +sentinel|masters +sentinel|primary +sentinel|master +sentinel|sentinels +sentinel|replicas +sentinel|slaves"
    echo "user sentinel-admin on #$password_hash ~* &* +@all"
    echo "sentinel sentinel-user sentinel-admin"
    printf 'sentinel sentinel-pass %s\n' "$password"
    echo "sentinel monitor $PRIMARY_SET $primary_host $primary_port $SENTINEL_QUORUM"
    printf 'sentinel auth-pass %s %s\n' "$PRIMARY_SET" "$password"
    echo "sentinel config-epoch $PRIMARY_SET $primary_epoch"
    # The epochs this Sentinel has seen and voted in, so it does not vote
    # twice in one.
    [ ! -r "$STATE" ] || grep -E '^sentinel (leader-epoch|current-epoch) ' "$STATE" || true
    # Sentinel would find the other pods through the primary. Naming them
    # connects it to the other Sentinels at once, also when the primary is
    # down. A Sentinel takes the news of a failover only over that connection.
    i=0
    while [ "$i" -lt "$VALKEY_REPLICAS" ]; do
        [ "$(peer "$i")" = "$primary_host" ] ||
            echo "sentinel known-replica $PRIMARY_SET $(peer "$i") $VALKEY_PORT"
        [ "$i" = "$ordinal" ] ||
            echo "sentinel known-sentinel $PRIMARY_SET $(peer "$i") $SENTINEL_PORT $(sentinel_id "$i")"
        i=$((i + 1))
    done
    cat /opt/valkey/sentinel.conf
} >"$conf.tmp"
mv "$conf.tmp" "$conf"
exec valkey-sentinel "$conf"
