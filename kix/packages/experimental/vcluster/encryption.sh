#!/bin/sh
# Writes the API server's encryption configuration for the Secrets in the
# virtual cluster's store.
#
# usage: encryption.sh <output file> <provider>...
# A provider is `identity`, which neither encrypts nor decrypts, or a folder
# that holds a key as the file `key`. The API server encrypts with the first
# and decrypts with any.
set -eu
umask 077
message=${TERMINATION_LOG:-/dev/termination-log}

out=$1
shift
providers=
for p in "$@"; do
  if [ "$p" = identity ]; then
    provider='{"identity":{}}'
  else
    key=$(tr -d '\n' < "$p/key")
    if [ "$(printf %s "$key" | base64 -d 2>/dev/null | wc -c)" -ne 32 ]; then
      echo "encryption: the key in $p is not 32 bytes in base64. Make one with: openssl rand -base64 32" | tee "$message" >&2
      exit 1
    fi
    # Each encrypted Secret names its key. The name comes from the key, so
    # that it stays the same in every role the key has.
    name=$(printf %s "$key" | sha256sum | cut -c 1-16)
    provider="{\"secretbox\":{\"keys\":[{\"name\":\"$name\",\"secret\":\"$key\"}]}}"
  fi
  providers=$providers${providers:+,}$provider
done
echo "{\"apiVersion\":\"apiserver.config.k8s.io/v1\",\"kind\":\"EncryptionConfiguration\",\"resources\":[{\"resources\":[\"secrets\"],\"providers\":[$providers]}]}" > "$out"
