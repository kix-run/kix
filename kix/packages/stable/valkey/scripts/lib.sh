# Shared by the start and preStop scripts. Every value comes from the
# container's environment, which the package sets:
#   VALKEY_PORT, SENTINEL_PORT   ports of valkey-server and Sentinel
#   HEADLESS_FQDN                the headless Service (Sentinel only)
#   VALKEY_REPLICAS              StatefulSet replicas (Sentinel only)
#   PRIMARY_SET                  the name Sentinel monitors (Sentinel only)
#   POD_NAME                     this pod's name, <statefulset>-<ordinal>
#   POD_IP                       this pod's address (Sentinel only)

# Pod ordinal and the stable DNS name of pod N. The headless Service
# publishes unready addresses, so a peer resolves before it is Ready.
ordinal=${POD_NAME##*-}
peer() {
    echo "${POD_NAME%-*}-$1.$HEADLESS_FQDN"
}
SELF=${HEADLESS_FQDN:+$(peer "$ordinal")}

# A config-file string holding $1 byte for byte: double quotes around a
# \xHH escape per byte, which valkey.conf and sentinel.conf decode. Line
# breaks, quotes, and a trailing newline from a Secret written with echo
# stay part of the value, as they do for clients reading the same Secret.
# Write it with printf: dash's echo expands backslash escapes.
conf_quote() {
    printf '"%s"' "$(printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n' | sed 's/../\\x&/g')"
}

# The password rules of an ACL user that accepts password $1, and the second one
# while the password changes. They hold hashes, so no character needs quoting.
password_rules() {
    for accepted in "$1" "${SECOND_PASSWORD:-}"; do
        [ -z "$accepted" ] ||
            printf '#%s ' "$(printf '%s' "$accepted" | sha256sum | cut -d ' ' -f 1)"
    done
}

# Sentinel and valkey-server look a peer's name up again each time they
# reconnect to it, and do nothing else until the lookup ends. A Sentinel that
# waits for a DNS server that does not answer misses the failover: after 2s it
# stops acting for 30s, and later it finds every replica out of date. So the
# containers find the peers in /etc/hosts, and follow_peers keeps that file up
# to date.
HOSTS=${HOSTS:-/etc/hosts}

# Prints the address DNS has for the name $1, or nothing. The option -s leaves
# out /etc/hosts.
look_up() {
    timeout 2 getent -s hosts:dns ahosts "$1" | awk 'NR == 1 { print $1 }'
}

# Prints the /etc/hosts for this pod, with the address DNS has for each peer. A
# peer whose lookup fails keeps the address it has in $HOSTS. A peer without an
# address is left out, and then the name goes to DNS.
peer_hosts() {
    echo "127.0.0.1 localhost"
    echo "::1 localhost ip6-localhost ip6-loopback"
    echo "$POD_IP $SELF $POD_NAME"
    i=0
    while [ "$i" -lt "$VALKEY_REPLICAS" ]; do
        if [ "$i" != "$ordinal" ]; then
            address=$(look_up "$(peer "$i")")
            [ -n "$address" ] ||
                address=$(awk -v name="$(peer "$i")" '$2 == name { print $1 }' "$HOSTS")
            [ -z "$address" ] || echo "$address $(peer "$i")"
        fi
        i=$((i + 1))
    done
}

# Writes $1 to $HOSTS in one write and without emptying the file first, so that
# a lookup never reads half of it. The comment line of spaces covers what is
# left of a longer text. The file is a mount, so it cannot be replaced.
write_hosts() {
    printf '%s\n#%*s\n' "$1" "$((4000 - ${#1}))" "" 1<>"$HOSTS"
}

# Touched after each round of follow_peers. The liveness probe of the sentinel
# container restarts it when the rounds stop.
FOLLOWED=/sentinel/followed

# Keeps $HOSTS up to date for as long as the container runs.
follow_peers() {
    written=
    while :; do
        hosts=$(peer_hosts)
        if [ "$hosts" != "$written" ]; then
            write_hosts "$hosts" && written=$hosts
        fi
        touch "$FOLLOWED"
        sleep 1
    done
}

# Whether follow_peers finished a round in the last minute. A round takes at
# most 2s for each peer.
peers_followed() {
    [ -n "$(find "$FOLLOWED" -newermt '-60 seconds' 2>/dev/null)" ]
}

# What this pod's Sentinel last knew of the primary and the epochs, kept on
# the data volume so that a replaced pod still knows it. It holds no password.
STATE=/data/sentinel.state

# Exists while start-valkey.sh waits for the Sentinels. The liveness probe
# passes then, because there is no valkey-server yet.
WAITING=/run/valkey/waiting

# Runs valkey-cli with "$@" against a Sentinel. Sentinel's default user takes
# no password, and an AUTH with one is an error, so the password variable is
# dropped.
sentinel_cli() {
    env -u REDISCLI_AUTH timeout 3 valkey-cli -p "$SENTINEL_PORT" "$@" 2>/dev/null
}

# Prints "epoch host port" of the primary the Sentinel on host $1 names, or
# nothing when it does not answer. The epoch counts failovers: of two
# Sentinels that disagree, the one with the higher epoch is right. It is read
# before the address, so a failover between the two replies cannot give the
# old address the new epoch.
primary_known_to() {
    printf 'SENTINEL PRIMARY %s\nSENTINEL GET-PRIMARY-ADDR-BY-NAME %s\n' "$PRIMARY_SET" "$PRIMARY_SET" |
        sentinel_cli -h "$1" |
        awk 'previous == "config-epoch" && epoch == "" { epoch = $0 }
             { host = previous; previous = $0 }
             END { if (epoch != "") print epoch, host, previous }'
}

# Prints "epoch host port" from the saved state, or nothing without one.
primary_saved() {
    [ -r "$STATE" ] || return 0
    awk '$2 == "monitor" { host = $4; port = $5 }
         $2 == "config-epoch" { epoch = $4 }
         END { if (host != "") print epoch + 0, host, port }' "$STATE"
}

# Prints the "epoch host port" of every pod's Sentinel that answers.
ask_sentinels() {
    i=0
    while [ "$i" -lt "$VALKEY_REPLICAS" ]; do
        primary_known_to "$(peer "$i")"
        i=$((i + 1))
    done
}

# Keeps the lines of stdin whose host is a pod of this StatefulSet. After a
# scale-down the saved primary can be a pod that is gone.
only_pods() {
    while read -r epoch host port; do
        i=0
        while [ "$i" -lt "$VALKEY_REPLICAS" ]; do
            [ "$host" != "$(peer "$i")" ] || echo "$epoch $host $port"
            i=$((i + 1))
        done
    done
}

# Prints "epoch host port" of the primary: the newest of the answers on stdin
# and this pod's saved state. Without either this is a first start, and pod 0
# is the primary.
newest_primary() {
    newest=$( (cat; primary_saved) | only_pods | sort -n | tail -n 1)
    echo "${newest:-0 $(peer 0) $VALKEY_PORT}"
}

# Whether $1 holds the answers of more than half of the pods' Sentinels. A
# failover needs the votes of more than half, so one of these answers then names
# the latest primary. With fewer, a pod that was away during the last failover
# could start as the primary with old data, when all pods stopped.
is_majority() {
    [ "$(echo "$1" | grep -c .)" -gt $((VALKEY_REPLICAS / 2)) ]
}

# The replica-priority of the rendered configuration, or Valkey's default.
CONF=/opt/valkey/valkey.conf
replica_priority() {
    awk '$1 == "replica-priority" || $1 == "slave-priority" { priority = $2 }
         END { print priority == "" ? 100 : priority }' "$CONF"
}

# Prints the replicas that a Sentinel would promote while the primary is down,
# from the view of every Sentinel that answers. The conditions are Sentinel's
# own. The two replies are lists of entries, each a run of lines that alternate
# field name and value and start with the field `name`.
candidates() {
    i=0
    while [ "$i" -lt "$VALKEY_REPLICAS" ]; do
        printf 'SENTINEL PRIMARY %s\nSENTINEL REPLICAS %s\n' "$PRIMARY_SET" "$PRIMARY_SET" |
            sentinel_cli -h "$(peer "$i")" | awk '
            function entry_ends() {
                if (field["flags"] ~ /(^|,)master(,|$)/)
                    longest = field["s-down-time"] + 10 * field["down-after-milliseconds"]
                else if (field["flags"] !~ /_down|disconnected/ && field["slave-priority"] > 0 &&
                    field["master-link-down-time"] <= longest)
                    print field["name"]
                split("", field)
            }
            NR % 2 { key = $0; next }
            key == "name" && "name" in field { entry_ends() }
            { field[key] = $0 }
            END { if ("name" in field) entry_ends() }'
        i=$((i + 1))
    done
}

# Prints "epoch host port" of the primary this pod has to start with, or fails
# while that is open: too few Sentinels answer, or this pod was the primary
# and the Sentinels can still promote another one. It must not start as the
# primary then, because both would take writes.
#
# While this pod is down, no replica can become a candidate, because a replica
# has to be in sync with the primary first. The candidates are read before the
# addresses, so a failover that ends between the two is not missed.
settled_primary() {
    others=$(candidates)
    answers=$(ask_sentinels)
    is_majority "$answers" || return 1
    primary=$(echo "$answers" | newest_primary)
    case "$primary" in
    *" $SELF "*) [ -z "$others" ] || return 1 ;;
    esac
    echo "$primary"
}

# Whether the Sentinels that gave the answers $1 can promote a pod without this
# one: more than half have to vote, and $SENTINEL_QUORUM have to see the primary
# down. This pod's own Sentinel does not run yet, so it is not among them.
can_promote_without_this() {
    is_majority "$1" && [ "$(echo "$1" | grep -c .)" -ge "$SENTINEL_QUORUM" ]
}

# Whether this pod's valkey-server runs as a primary. The two containers hold
# the password in different variables.
is_primary() {
    [ "$(REDISCLI_AUTH=${REDISCLI_AUTH:-$VALKEY_PASSWORD} timeout 3 valkey-cli -p "$VALKEY_PORT" ROLE 2>/dev/null | head -n 1)" = master ]
}

# Whether a Sentinel counts the primary as down. After a pod is replaced, the
# Sentinels need up to 15s to reach it at its new address.
primary_seen_down() {
    i=0
    while [ "$i" -lt "$VALKEY_REPLICAS" ]; do
        echo "SENTINEL PRIMARY $PRIMARY_SET" | sentinel_cli -h "$(peer "$i")"
        i=$((i + 1))
    done | awk 'previous == "flags" && /_down/ { down = 1 }
                { previous = $0 }
                END { exit !down }'
}

# Waits until this pod's valkey-server is in sync with the primary and no
# Sentinel counts that primary as down, then lets Sentinel promote it. It
# starts with replica-priority 0, which rules it out: what it loaded from its
# own disk can be old, and Sentinel cannot tell.
allow_promotion() {
    until timeout 3 valkey-cli -p "$VALKEY_PORT" INFO replication 2>/dev/null | tr -d '\r' |
        grep -qx -e role:master -e master_link_status:up &&
        ! primary_seen_down &&
        [ "$(timeout 3 valkey-cli -p "$VALKEY_PORT" CONFIG SET replica-priority "$(replica_priority)")" = OK ]; do
        sleep 1
    done
}

# Whether the primary at host $1 and port $2 refuses this pod's password. It does
# while a rollout changes the password, until the primary's own pod has
# restarted.
password_refused() {
    case "$(REDISCLI_AUTH=$VALKEY_PASSWORD timeout 3 valkey-cli -h "$1" -p "$2" PING 2>&1)" in
    *WRONGPASS* | *NOAUTH*) return 0 ;;
    esac
    return 1
}

# Whether every other Sentinel that answers can reach this pod's Sentinel, and
# sees this pod as the primary or as a replica with a working link to it that it
# may promote.
# While the primary is down there is nothing to copy from, and the pod passes.
# It also passes when the primary refuses its password: waiting would stop the
# rollout before the primary's pod gets the new one.
joined() {
    # shellcheck disable=SC2046 # split "epoch host port"
    set -- $(primary_known_to localhost)
    [ $# = 3 ] || return 1
    ! password_refused "$2" "$3" || return 0
    run_id=$(REDISCLI_AUTH=$VALKEY_PASSWORD timeout 3 valkey-cli -p "$VALKEY_PORT" INFO server |
        tr -d '\r' | sed -n 's/^run_id://p')
    i=0
    while [ "$i" -lt "$VALKEY_REPLICAS" ]; do
        [ "$i" = "$ordinal" ] || seen_by "$(peer "$i")" "$run_id" "$(replica_priority)" || return 1
        i=$((i + 1))
    done
}

# Joined, from the view of the Sentinel on host $1. $2 is the run ID of this
# pod's valkey-server, which is new at every start: for up to 10s after a
# restart, Sentinel still reports what it read from the previous process. $3 is
# the replica-priority of a replica that Sentinel may promote. The three replies are lists of entries, each a run of lines that alternate field
# name and value and start with the field `name`.
seen_by() {
    for list in PRIMARY REPLICAS SENTINELS; do
        echo "SENTINEL $list $PRIMARY_SET"
    done | sentinel_cli -h "$1" | awk -v self="$SELF" -v run_id="$2" -v priority="$3" '
        function entry_ends() {
            if (field["flags"] ~ /(^|,)master(,|$)/) {
                answered = 1
                primary = field["ip"]
                down = field["flags"] ~ /[so]_down/
            } else if (field["ip"] == self && field["flags"] == "slave") {
                replica = field["runid"] == run_id && field["master-link-status"] == "ok" &&
                    field["master-host"] == primary && field["slave-priority"] == priority
            } else if (field["ip"] == self && field["flags"] == "sentinel") {
                sentinel = 1
            }
            split("", field)
        }
        NR % 2 { key = $0; next }
        key == "name" { entry_ends() }
        { field[key] = $0 }
        END {
            entry_ends()
            exit answered && !(sentinel && (down || primary == self || replica))
        }'
}

# Whether another pod is the primary, and every Sentinel that answers says so.
# A Sentinel that has not heard of the failover would send the pods that start
# after this one to the old primary.
handed_over() {
    here=$(primary_known_to localhost)
    case "$here" in
    "" | *" $SELF "*) return 1 ;;
    esac
    i=0
    while [ "$i" -lt "$VALKEY_REPLICAS" ]; do
        if [ "$i" != "$ordinal" ]; then
            there=$(primary_known_to "$(peer "$i")")
            [ -z "$there" ] || [ "$there" = "$here" ] || return 1
        fi
        i=$((i + 1))
    done
}
