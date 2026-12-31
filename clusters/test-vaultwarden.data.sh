#!/usr/bin/env bash
# Write or read test data in clusters/test-vaultwarden.nix, for
# scripts/upgrade-package.py. It needs `curl` and `jq`.
#
# usage: clusters/test-vaultwarden.data.sh write|read <label>
# covers: experimental.vaultwarden
#
# `write` registers an account that carries the label, and stores a note with an
# attached file. The account and the note are rows in PostgreSQL. The file and
# the key that signs logins are in /data. `write` also keeps a checksum of that
# key there. `read` compares the key with the checksum, signs in, and reads the
# note and the file.
#
# A Bitwarden client encrypts everything it sends. Vaultwarden stores it unread,
# so this script sends made-up values in the same format.
set -euo pipefail

dir=$(mktemp -d)
kubectl -n vault port-forward svc/vaultwarden :8080 >"$dir/port" &
forward=$!
trap 'kill "$forward"; rm -r "$dir"' EXIT
for _ in $(seq 20); do
  port=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\).*/\1/p' "$dir/port")
  [ -z "$port" ] || break
  sleep 1
done
url="http://127.0.0.1:$port"

vault() { kubectl -n vault exec deploy/vaultwarden -c vaultwarden -- "$@"; }
sealed() { # TEXT, in the format of an encrypted value
  echo "2.$(head -c 16 /dev/zero | base64)|$(printf %-32s "$1" | base64 -w0)|$(head -c 32 /dev/zero | base64 -w0)"
}
call() { # PATH [CURL ARGUMENTS...]
  local path=$1
  shift
  # Vaultwarden refuses a login without the version of the client.
  curl -sS --fail-with-body --max-time 30 -H 'Bitwarden-Client-Version: 2026.11.0' "$@" "$url/$path"
}
login() { # LABEL
  call identity/connect/token \
    -d grant_type=password -d scope='api offline_access' -d client_id=web \
    -d deviceType=9 -d deviceIdentifier=00000000-0000-4000-8000-000000000001 -d deviceName=test \
    --data-urlencode "username=upgrade-$1@example.test" --data-urlencode "password=$hash" |
    jq -r .access_token
}

case "${1:-} ${2:+label}" in
  "write label" | "read label") ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
json=(-H 'Content-Type: application/json' -d @-)
hash=$(printf %-32s "upgrade-$2" | base64 -w0)

if [ "$1" = write ]; then
  if ! token=$(login "$2" 2>/dev/null); then
    mail=upgrade-$2@example.test
    # Without a mail server, Vaultwarden answers with the token it would mail.
    proof=$(jq -n --arg mail "$mail" '{email: $mail, name: $mail}' |
      call identity/accounts/register/send-verification-email "${json[@]}" | tr -d '"')
    jq -n --arg mail "$mail" --arg proof "$proof" --arg hash "$hash" --arg key "$(sealed key)" \
      '{email: $mail, emailVerificationToken: $proof, masterPasswordHash: $hash,
        userSymmetricKey: $key, userAsymmetricKeys: {publicKey: $hash, encryptedPrivateKey: $key},
        kdf: 0, kdfIterations: 600000}' |
      call identity/accounts/register/finish "${json[@]}" >/dev/null
    token=$(login "$2")
  fi
  note=$(jq -n --arg name "$(sealed "note $2")" '{type: 2, name: $name, secureNote: {type: 0}}' |
    call api/ciphers -H "Authorization: Bearer $token" "${json[@]}" | jq -r .id)
  printf 'file of %s' "$2" >"$dir/file"
  call "api/ciphers/$note/attachment" -H "Authorization: Bearer $token" \
    -F "key=$(sealed key)" -F "data=@$dir/file;filename=$(sealed file)" >/dev/null
  vault sh -c "sha256sum /data/rsa_key.pem > /data/upgrade-$2.sha256"
  echo "wrote the account, a note, and a file for $2"
else
  vault sha256sum -c "/data/upgrade-$2.sha256"
  token=$(login "$2")
  call api/ciphers -H "Authorization: Bearer $token" >"$dir/notes"
  wanted=$(sealed "note $2")
  jq -e --arg name "$wanted" '.data | length > 0 and all(.name == $name)' "$dir/notes"
  path=$(jq -r '.data[0] | "api/ciphers/\(.id)/attachment/\(.attachments[0].id)"' "$dir/notes")
  link=$(call "$path" -H "Authorization: Bearer $token" | jq -r .url)
  # The link starts with the domain from the package's options.
  file=$(call "attachments/${link#*/attachments/}")
  echo "$file"
  [ "$file" = "file of $2" ]
fi
