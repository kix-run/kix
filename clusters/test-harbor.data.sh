#!/usr/bin/env bash
# Write or read test data in clusters/test-harbor.nix, for
# scripts/upgrade-package.py. It needs `crane`, and port 8443 free on this
# machine, because clients follow the address Harbor gives them.
#
# usage: clusters/test-harbor.data.sh write|read <label>
# covers: stable.harbor
#
# `write` pushes an image of random data to library/upgrade:<label> through the
# Ingress. `read` pulls it, checks each layer against its digest, and pushes
# and pulls a second image. Core signs in to the registry for both with
# registryPassword, against the htpasswd line the registry's init container
# writes.
set -euo pipefail

host=harbor.localhost:8443
work=$(mktemp -d)
export DOCKER_CONFIG=$work/docker
kubectl -n ingress-system port-forward svc/ingress-nginx 8443:443 >"$work/forward.log" 2>&1 &
forward=$!
trap 'kill $forward; rm -r "$work"' EXIT

for _ in $(seq 30); do
  curl -sk --resolve "$host:127.0.0.1" -o /dev/null "https://$host/api/v2.0/ping" && break
  sleep 1
done
crane auth login "$host" -u admin -p Harbor12345 --insecure

push() { # TAG
  head -c 5000000 /dev/urandom >"$work/data"
  tar -C "$work" -cf "$work/layer.tar" data
  crane append --insecure --new_layer "$work/layer.tar" --new_tag "$host/library/upgrade:$1"
}

pull() { # TAG
  # crane compares each layer with its digest as it reads it.
  crane pull --insecure "$host/library/upgrade:$1" "$work/image.tar"
  echo "pulled library/upgrade:$1, $(stat -c %s "$work/image.tar") bytes"
}

case "${1:-} ${2:+label}" in
  "write label") push "$2" ;;
  "read label")
    pull "$2"
    push "again-$2"
    pull "again-$2"
    ;;
  *)
    echo "usage: $0 write|read <label>" >&2
    exit 2
    ;;
esac
