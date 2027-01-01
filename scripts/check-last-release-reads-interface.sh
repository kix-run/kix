#!/usr/bin/env bash
# Build a consumer with the last release of Kix against the interface file that
# this checkout writes for it.
#
# A platform and its consumers upgrade Kix at different times, so a new field
# in the interface must not stop a consumer on an older Kix. The consumer is
# clusters/test-consumers/acme.nix, as it was in that release.
#
#   scripts/check-last-release-reads-interface.sh [TAG]
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
system="$(nix eval --raw --impure --expr builtins.currentSystem)"
tag="${1:-$(git ls-remote --tags --refs --sort=-v:refname origin 'v*' |
  sed -nE 's#.*refs/tags/(v[0-9]+\.[0-9]+\.[0-9]+)$#\1#p' | sed -n 1p)}"
if [ -z "$tag" ]; then
  echo "No release tag on origin. Name one: $0 v0.16.0" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

interface="$(nix build --no-link --print-out-paths \
  ".#legacyPackages.$system.kixClusters.consumers-platform.activationFiles.interfaces.acme")"

git fetch --quiet --depth 1 origin "refs/tags/$tag"
git init --quiet "$work"
git archive FETCH_HEAD | tar -x -C "$work"
cp -- "$interface" "$work/clusters/test-consumers/kix-interface/test-platform.json"
git -C "$work" add --all

if ! nix eval --json "git+file://$work#legacyPackages.$system.kixClusters.consumers-acme.rawManifests" >/dev/null; then
  echo "A consumer on Kix $tag cannot read the interface file of this checkout. Change what the platform writes (interfaceOf in kix/lib/eval/consumers.nix) so that the older Kix reads it." >&2
  exit 1
fi
echo "A consumer on Kix $tag builds against this checkout's interface file."
