#!/usr/bin/env bash
# Check that a version branch (such as `0.11`) stays aligned with its latest
# release tag unless `cli/Cargo.toml` bumps the patch version for a new release.
#
# Kix generates its package catalog and option reference from the code in the
# same checkout. Allowing unpublished code or package edits onto `0.11` would
# publish `0.11` docs describing options that `v0.11.0` users do not have.
#
# Usage:
#   docs/scripts/check-version-branch.sh <major.minor> <git-ref> [--deploy]
set -euo pipefail

branch=${1:?usage: check-version-branch.sh <major.minor> <git-ref> [--deploy]}
ref=${2:?usage: check-version-branch.sh <major.minor> <git-ref> [--deploy]}
mode=${3:-}

case "$branch" in
  *[!0-9.]* | .* | *. | *..* | '')
    echo "error: '$branch' is not a <major>.<minor> version branch" >&2
    exit 1
    ;;
esac
if [ "$(awk -F. '{print NF}' <<<"$branch")" -ne 2 ]; then
  echo "error: '$branch' is not a <major>.<minor> version branch" >&2
  exit 1
fi

tags=$(git tag -l "v${branch}.*" --sort=-v:refname | grep -v -- - || true)
base_tag=$(head -n1 <<<"$tags")
if [ -z "$base_tag" ]; then
  echo "error: version branch '$branch' has no release tag matching 'v${branch}.*'" >&2
  exit 1
fi

cargo_version=$(
  git show "${ref}:cli/Cargo.toml" | awk '
    /^\[workspace\.package\]/ { in_ws = 1; next }
    /^\[/ { in_ws = 0 }
    in_ws && /^[[:space:]]*version[[:space:]]*=/ {
      gsub(/^[^"]*"|".*$/, "")
      print
      exit
    }
  '
)
if [ -z "$cargo_version" ]; then
  echo "error: could not read workspace.package.version from ${ref}:cli/Cargo.toml" >&2
  exit 1
fi

cargo_minor=$(cut -d. -f1-2 <<<"$cargo_version")
if [ "$cargo_minor" != "$branch" ]; then
  echo "error: ${ref}:cli/Cargo.toml has version $cargo_version, expected minor $branch" >&2
  exit 1
fi

if ! git rev-parse -q --verify "refs/tags/v${cargo_version}" >/dev/null; then
  if [ "$mode" = "--deploy" ]; then
    echo "error: branch '$branch' sets cli/Cargo.toml to $cargo_version, which has no release tag v${cargo_version} yet" >&2
    exit 1
  fi
  # A pull request preparing an unreleased patch version may touch code.
  exit 0
fi

bad=()
while IFS= read -r path; do
  [ -n "$path" ] || continue
  case "$path" in
    docs/* | .github/workflows/*) ;;
    *) bad+=("$path") ;;
  esac
done < <(git diff --name-only "$base_tag" "$ref")

if [ "${#bad[@]}" -gt 0 ]; then
  echo "error: branch '$branch' builds live docs for v${cargo_version} (including generated package reference pages)." >&2
  echo "Only files under docs/ and .github/workflows/ may differ from $base_tag without bumping cli/Cargo.toml:" >&2
  printf '  %s\n' "${bad[@]}" >&2
  exit 1
fi
