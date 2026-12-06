#!/usr/bin/env bash
# Build the docs of a release's version branch with this checkout's theme.
# pages.yml runs it to publish each release's docs. docs-site.yml runs it on
# a pull request that changes the theme, so a theme file that does not build
# on an older release fails before the merge.
#
# The script checks out the branch at <work dir>/kix-<branch> and applies
# prepare-release-docs.sh to it. It checks out the kix-examples commit that
# the branch's docs/flake.lock names at <work dir>/kix-examples-<branch>,
# from the clone at <work dir>/kix-examples. Then it builds the branch's
# docs against that commit. Arguments after the flake output go to
# `nix build`.
#
# Usage: build-release-docs.sh <branch> <flake output> <work dir> [nix build args...]
#        build-release-docs.sh --branches
#
# --branches prints the version branches the site builds, newest first. The
# first one is published as the latest release.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)

if [ "${1:-}" = --branches ]; then
  git -C "$root" for-each-ref --format='%(refname:lstrip=3)' 'refs/remotes/origin/[0-9]*.[0-9]*' \
    | grep -E '^[0-9]+\.[0-9]+$' \
    | sort -t. -k1,1nr -k2,2nr || true
  exit 0
fi

usage="usage: build-release-docs.sh <branch> <flake output> <work dir> [nix build args...]"
branch=${1:?$usage}
output=${2:?$usage}
work=${3:?$usage}
shift 3
work=$(cd "$work" && pwd)

git -C "$root" worktree add "$work/kix-$branch" "origin/$branch"
"$root/docs/scripts/prepare-release-docs.sh" "$work/kix-$branch"
rev=$(nix run --inputs-from "$root" nixpkgs#jq -- -r '.nodes["kix-examples"].locked.rev' "$work/kix-$branch/docs/flake.lock")
git -C "$work/kix-examples" worktree add "$work/kix-examples-$branch" "$rev"
nix build "$work/kix-$branch/docs#$output" \
  --override-input kix-examples "git+file://$work/kix-examples-$branch" \
  --print-build-logs \
  "$@"
