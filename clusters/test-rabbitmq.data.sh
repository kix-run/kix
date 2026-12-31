#!/usr/bin/env bash
# Write or read test data in clusters/test-rabbitmq.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-rabbitmq.data.sh write|read <label>
# covers: experimental.rabbitmq-cluster
#
# `write` creates a user and a durable quorum queue that carry the label, in
# `rabbitmq` and in `rabbitmq-ha`, and stores 100 persistent messages in each
# queue. `read` signs in as the user, reads all messages, and puts them back. It
# also waits until every node of the cluster has the queue online.
set -euo pipefail

count=100

# Run the script on standard input in the first pod of a cluster. `admin` there
# signs in with the default user that the operator writes into the pod.
on() { # CLUSTER ARGUMENTS...
  local cluster=$1
  shift
  { cat <<'EOF'; cat; } | kubectl -n messaging exec -i "$cluster-server-0" -c rabbitmq -- bash -s -- "$@"
set -euo pipefail
conf() { sed -n "s/^default_$1 *= *//p" /etc/rabbitmq/conf.d/*default_user.conf | head -1; }
user=$(conf user) pass=$(conf pass)
ctl() { rabbitmqctl -q "$@" </dev/null; }
# Each cluster has one virtual host, and the two have different names.
vhost=$(ctl list_vhosts --no-table-headers)
admin() { rabbitmqadmin -u "$user" -p "$pass" --vhost "$vhost" "$@" </dev/null; }
EOF
}

case "${1:-} ${2:+label}" in
  "write label")
    for cluster in rabbitmq rabbitmq-ha; do
      on "$cluster" "upgrade-$2" "$count" <<'EOF'
ctl list_users | grep -q "^$1[[:space:]]" || ctl add_user "$1" "$1"
admin declare queue --name "$1" --type quorum --durable true
admin purge queue --name "$1" >/dev/null
for i in $(seq "$2"); do
  admin publish message --routing-key "$1" --payload "$1-$i." --properties '{"delivery_mode": 2}' >/dev/null
done
EOF
      echo "$cluster: wrote $count messages"
    done
    ;;
  "read label")
    for cluster in rabbitmq rabbitmq-ha; do
      nodes=1
      [ "$cluster" = rabbitmq ] || nodes=3
      on "$cluster" "upgrade-$2" "$count" "$nodes" <<'EOF'
ctl authenticate_user "$1" "$1" >/dev/null
for _ in $(seq 60); do
  # One line for each node that has a copy of the queue.
  online=$(rabbitmq-queues -q quorum_status "$1" --vhost "$vhost" </dev/null | grep -cE 'leader|follower' || true)
  [ "$online" != "$3" ] || break
  sleep 3
done
echo "$1: online on $online of $3 nodes"
[ "$online" = "$3" ]
got=$(admin get messages --queue "$1" --count "$2" --ack-mode ack_requeue_true)
found=$(grep -oE "$1-[0-9]+\." <<<"$got" | sort -u | wc -l || true)
echo "$1: $found of $2 messages"
[ "$found" = "$2" ]
EOF
    done
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
