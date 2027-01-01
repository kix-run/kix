#!/bin/sh
# Starts `bao server`. With self-initialization on, pod 0 also loads the
# initialize stanza until the cluster has been initialized once. Later, pod 0
# on a new volume has to join its peers, and with the stanza it would
# initialize a second cluster with no data.
set -eu

set -- -config="$CONFIG_DIR/server.json"
account=${ACCOUNT_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}

fail() {
  echo "start: $1" >&2
  exit 1
}

# Prints yes, no, or why it cannot tell. The StatefulSet makes pod 1, and with
# it PEER_CLAIM, only after pod 0 was ready, so the claim exists once the
# cluster has been initialized. A single pod has no peer and no PEER_CLAIM.
initialized_before() {
  [ -n "$PEER_CLAIM" ] || { echo no; return; }
  url="https://kubernetes.default.svc/api/v1/namespaces/$(cat "$account/namespace")/persistentvolumeclaims/$PEER_CLAIM"
  if answer=$(SSL_CERT_FILE="$account/ca.crt" wget -T 10 -q -O /dev/null --header "Authorization: Bearer $(cat "$account/token")" "$url" 2>&1); then
    echo yes
  else
    case "$answer" in
      *" 404 "*) echo no ;;
      *) echo "$answer" ;;
    esac
  fi
}

# The pod's status shows this text once the pod has stopped. OpenBao's own
# error is the only sign that the volume holds no secrets.
explain_failed_start() {
  echo "Read this pod's log. If OpenBao ended with \"self-initialization failed: refusing to unseal\", its first start failed and the volume holds no secrets, because nobody could sign in yet. Delete the claim data-$POD_NAME and this pod, and OpenBao starts again on a new volume. After any other error, keep the claim: it may hold secrets." \
    > "${TERMINATION_LOG:-/dev/termination-log}"
}

if [ "$SELF_INIT" = "true" ] && [ "${POD_NAME##*-}" = "0" ]; then
  new_volume=""
  if [ ! -e "$DATA_DIR/vault.db" ]; then
    new_volume=yes
    # Self-initialization reads both. When it fails, OpenBao has already
    # written to the volume and never unseals it again.
    for file in token ca.crt; do
      [ -s "$account/$file" ] || fail "$account/$file is missing, and self-initialization needs it. Nothing was written to the volume."
    done
  fi

  before=$(initialized_before)
  case "$before" in
    no)
      set -- "$@" -config="$INIT_DIR/init.json"
      [ -n "$new_volume" ] || explain_failed_start
      ;;
    yes)
      [ -z "$new_volume" ] || echo "start: the volume is new and the claim $PEER_CLAIM exists, so the cluster was initialized before. This pod joins its peers and does not initialize a new cluster."
      ;;
    *)
      [ -z "$new_volume" ] || fail "cannot tell whether the claim $PEER_CLAIM exists, so this pod does not initialize a cluster: $before"
      echo "start: cannot tell whether the claim $PEER_CLAIM exists: $before. The volume is not new, so OpenBao starts from it."
      ;;
  esac
fi

exec bao server "$@"
