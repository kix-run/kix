#!/bin/sh
# preStop hooks of the Sentinel topology. $1 is the container:
#   valkey    while this pod is the primary, ask Sentinel to hand over to a
#             replica
#   sentinel  wait until another pod is the primary and every running Sentinel
#             knows it, so this pod's Sentinel outlives the valkey hook and
#             can tell the others
# Both stop waiting 25s after the hook starts. The kubelet stops a hook
# that is still running when the pod's termination grace period ends.
set -u
. /opt/valkey/lib.sh

deadline=$(($(date +%s) + 25))

# The kubelet records a hook's own output only when the hook fails, so the
# messages go to the stderr of the container's main process, which is the
# container log.
log() {
    echo "prestop: $*" 2>/dev/null >/proc/1/fd/2
}

is_primary() {
    [ "$(timeout 3 valkey-cli -p "$VALKEY_PORT" ROLE 2>/dev/null | head -n 1)" = master ]
}

# Asks Sentinel for a failover and prints its answer. In a coordinated failover
# the primary stops taking writes, waits until the replica has them all, and
# swaps roles with it, so no confirmed write is lost. Valkey 8 has only the
# plain failover, which can lose writes the replica does not have yet, so the
# hook holds new writes back while it runs.
fail_over() {
    reply=$(sentinel_admin FAILOVER "$PRIMARY_SET" COORDINATED)
    case "$reply" in
    *"wrong number of arguments"*)
        timeout 3 valkey-cli -p "$VALKEY_PORT" CLIENT PAUSE 5000 WRITE >/dev/null
        reply=$(sentinel_admin FAILOVER "$PRIMARY_SET")
        ;;
    esac
    echo "$reply"
}

sentinel_admin() {
    timeout 5 valkey-cli -p "$SENTINEL_PORT" --user sentinel-admin SENTINEL "$@" 2>&1
}

# Sentinel refuses while a failover runs or no replica is fit, and gives up on
# one that takes too long, so the hook asks again.
hand_over() {
    is_primary || return 0
    log "this pod is the primary; handing over"
    while [ "$(date +%s)" -lt "$deadline" ]; do
        answer=$(fail_over)
        sleep 1
        if ! is_primary; then
            log "this pod is a replica now"
            return 0
        fi
    done
    log "still the primary after 25s; Sentinel's last answer to SENTINEL FAILOVER: $answer"
}

wait_handed_over() {
    while [ "$(date +%s)" -lt "$deadline" ]; do
        ! handed_over || return 0
        sleep 1
    done
    log "the Sentinels do not agree on another primary after 25s"
}

case "$1" in
valkey) hand_over ;;
sentinel) wait_handed_over ;;
esac
exit 0
