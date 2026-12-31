#!/usr/bin/env bash
# Write or read test data in clusters/test-keycloak.nix, for
# scripts/upgrade-package.py.
#
# usage: clusters/test-keycloak.data.sh write|read <label>
# covers: experimental.keycloak experimental.stackgres-cluster experimental.stackgres-database
#
# `write` creates a realm that carries the label, with one user and one client,
# and records a checksum of the realm's active keys in the realm.
#
# `read` compares the keys with that checksum and logs in as the user. A login
# needs the stored password, the client, and the private key of the realm.
set -euo pipefail

case "${1:-} ${2:+label}" in
  "write label" | "read label") ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac

# Keycloak's own client runs in the container, so the test needs no route and
# no port-forward.
kubectl -n auth exec -i deploy/keycloak -c keycloak -- bash -s -- "$1" "$2" <<'REMOTE'
set -euo pipefail
action=$1 realm=upgrade-$2
# A test value only; it protects nothing.
password=upgrade-test-1
config=/tmp/upgrade-$RANDOM.config

# The script itself arrives on stdin, so kcadm must not read it.
kcadm() { /opt/keycloak/bin/kcadm.sh "$@" </dev/null; }
login() { kcadm config credentials --config "$1" --server http://127.0.0.1:8080 "${@:2}"; }
admin() { kcadm "$@" --config "$config"; }
keys() { admin get keys -r "$realm" --fields active | sha256sum | cut -c1-16; }

login "$config" --realm master --user "$KC_BOOTSTRAP_ADMIN_USERNAME" --password "$KC_BOOTSTRAP_ADMIN_PASSWORD"

if [ "$action" = write ]; then
  if ! admin get "realms/$realm" --fields realm >/dev/null 2>&1; then
    admin create realms -s "realm=$realm" -s enabled=true
    admin create clients -r "$realm" -s clientId=upgrade -s publicClient=true -s directAccessGrantsEnabled=true
    # A user without a name or an email address must complete the profile first.
    admin create users -r "$realm" -s username=user -s enabled=true \
      -s email=user@example.com -s firstName=Upgrade -s lastName=Test
    admin set-password -r "$realm" --username user --new-password "$password"
    now=$(keys)
    admin update "realms/$realm" -s "attributes.upgradeKeys=$now"
  fi
  exit 0
fi

stored=$(admin get "realms/$realm" --fields 'attributes(upgradeKeys)')
now=$(keys)
[[ $stored == *"\"$now\""* ]] || { echo "wrong: the keys of $realm changed: $stored, now $now" >&2; exit 1; }
echo "ok: the keys of $realm are unchanged"
login "$config.user" --realm "$realm" --client upgrade --user user --password "$password"
echo "ok: the user of $realm can log in"
REMOTE
