# Shared by the start and preStop scripts. Every value comes from the
# container's environment, which the package sets:
#   VALKEY_PORT, SENTINEL_PORT   ports of valkey-server and Sentinel
#   HEADLESS_FQDN                the headless Service (Sentinel only)
#   VALKEY_REPLICAS              StatefulSet replicas (Sentinel only)
#   PRIMARY_SET                  the name Sentinel monitors (Sentinel only)
#   POD_NAME                     this pod's name, <statefulset>-<ordinal>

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

# What this pod's Sentinel last knew of the primary and the epochs, kept on
# the data volume so that a replaced pod still knows it. It holds no password.
STATE=/data/sentinel.state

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

# Prints "epoch host port" of the primary: the newest of what the running
# Sentinels and this pod's saved state say. Without either this is a first
# start, and pod 0 is the primary.
find_primary() {
    for _ in 1 2 3; do
        answers=$(ask_sentinels)
        [ -z "$answers" ] || break
        sleep 2
    done
    newest=$( (echo "$answers"; primary_saved) | only_pods | sort -n | tail -n 1)
    echo "${newest:-0 $(peer 0) $VALKEY_PORT}"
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
# sees this pod as the primary or as a replica with a working link to it.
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
        [ "$i" = "$ordinal" ] || seen_by "$(peer "$i")" "$run_id" || return 1
        i=$((i + 1))
    done
}

# Joined, from the view of the Sentinel on host $1. $2 is the run ID of this
# pod's valkey-server, which is new at every start: for up to 10s after a
# restart, Sentinel still reports what it read from the previous process. The
# three replies are lists of entries, each a run of lines that alternate field
# name and value and start with the field `name`.
seen_by() {
    for list in PRIMARY REPLICAS SENTINELS; do
        echo "SENTINEL $list $PRIMARY_SET"
    done | sentinel_cli -h "$1" | awk -v self="$SELF" -v run_id="$2" '
        function entry_ends() {
            if (field["flags"] ~ /(^|,)master(,|$)/) {
                answered = 1
                primary = field["ip"]
                down = field["flags"] ~ /[so]_down/
            } else if (field["ip"] == self && field["flags"] == "slave") {
                replica = field["runid"] == run_id && field["master-link-status"] == "ok" &&
                    field["master-host"] == primary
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
