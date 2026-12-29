#!/bin/sh
# Container probes. $1 is the mode:
#   liveness   valkey-server answers PONG, or is loading its dataset
#              (LOADING), is a replica without a primary (MASTERDOWN), or
#              cannot write to its volume (MISCONF), or the start script still
#              waits for the Sentinels. A server that cannot write still
#              answers reads, and a restart does not free a full volume.
#   readiness  valkey-server answers PONG
#   sentinel   Sentinel answers PONG, and the addresses of the other pods are
#              kept up to date
#   joined     Sentinel answers PONG, and since it started the other
#              Sentinels have once seen this pod in sync. A rolling restart
#              stops the next pod when this one is Ready, and the next pod can
#              be the primary, which needs a replica that has all its data.
set -u

case "$1" in
sentinel | joined)
    reply=$(env -u REDISCLI_AUTH timeout 3 valkey-cli -p "$SENTINEL_PORT" ping 2>&1)
    ;;
*)
    reply=$(timeout 3 valkey-cli -p "$VALKEY_PORT" ping 2>&1)
    ;;
esac

case "$1:$reply" in
joined:PONG)
    # Later the pod stays Ready when it loses the primary, as in a failover.
    [ ! -e /sentinel/joined ] || exit 0
    . /opt/valkey/lib.sh
    if joined; then
        touch /sentinel/joined
        exit 0
    fi
    reply="another Sentinel does not see this pod in sync with the primary yet"
    ;;
sentinel:PONG)
    . /opt/valkey/lib.sh
    ! peers_followed || exit 0
    reply="follow_peers has not updated the addresses of the other pods for a minute"
    ;;
*:PONG) exit 0 ;;
liveness:*LOADING* | liveness:*MASTERDOWN* | liveness:MISCONF*) exit 0 ;;
liveness:*)
    . /opt/valkey/lib.sh
    [ ! -e "$WAITING" ] || exit 0
    ;;
esac
echo "$reply"
exit 1
