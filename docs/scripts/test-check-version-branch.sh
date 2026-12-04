#!/usr/bin/env bash
# Unit test for docs/scripts/check-version-branch.sh in a scratch git repo.
set -euo pipefail

script_path=$(cd "$(dirname "$0")" && pwd)/check-version-branch.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cd "$tmp"
git init -q
git config user.name test
git config user.email test@example.invalid
git config commit.gpgsign false
git config tag.gpgsign false

mkdir -p cli docs/src .github/workflows kix/packages/stable/demo
cat > cli/Cargo.toml <<'EOF'
[workspace.package]
version = "0.11.0"
EOF
echo "initial doc" > docs/src/page.md
echo "pkg" > kix/packages/stable/demo/default.nix
git add -A
git commit -qm "release 0.11.0"
git tag v0.11.0

# 1. Exact tag passes in both normal and --deploy mode.
git checkout -qb 0.11 v0.11.0
"$script_path" 0.11 HEAD
"$script_path" 0.11 HEAD --deploy

# 2. Docs and workflow edits on 0.11 pass in both modes.
echo "updated doc" > docs/src/page.md
echo "name: test" > .github/workflows/pages.yml
git add -A
git commit -qm "docs update"
"$script_path" 0.11 HEAD
"$script_path" 0.11 HEAD --deploy

# 3. Package edit without version bump fails in both modes.
echo "changed pkg" > kix/packages/stable/demo/default.nix
git add -A
git commit -qm "accidental pkg edit"
if "$script_path" 0.11 HEAD 2>/dev/null; then
  echo "FAIL: expected package edit without version bump to fail" >&2
  exit 1
fi
if "$script_path" 0.11 HEAD --deploy 2>/dev/null; then
  echo "FAIL: expected package edit in --deploy mode to fail" >&2
  exit 1
fi

# 4. Bumping Cargo.toml to an untagged patch passes PR mode, fails --deploy mode.
cat > cli/Cargo.toml <<'EOF'
[workspace.package]
version = "0.11.1"
EOF
git add cli/Cargo.toml
git commit -qm "prepare 0.11.1"
"$script_path" 0.11 HEAD
if "$script_path" 0.11 HEAD --deploy 2>/dev/null; then
  echo "FAIL: expected untagged 0.11.1 to fail --deploy mode" >&2
  exit 1
fi

# 5. Once v0.11.1 is tagged, --deploy passes again.
git tag v0.11.1
"$script_path" 0.11 HEAD --deploy

echo "ok"
