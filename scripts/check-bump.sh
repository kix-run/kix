#!/usr/bin/env bash
# Report whether a package version bump is complete.
#
# A version bump changes files outside the package: docs
# excerpts, unit tests that name a version, vendored CRDs. This script runs
# the checks that find them and prints one line for each. The output of
# each check goes to a log file, which a failing line names. Run it from
# the repository root after committing the bump.
#
# The script does not test the upgrade on a cluster. `scripts/upgrade-package.py
# test` does, and this script holds the change records against its result.
#
# usage: scripts/check-bump.sh <package-dir> <old-version> [<base-commit> [<result>]]
#
#   package-dir   the package folder, such as kix/packages/stable/valkey
#   old-version   the version the package pinned before, such as 8.1.10
#   base-commit   the commit the branch started from. The default is the
#                 merge base with origin/main.
#   result        the result.json of the upgrade test. Name it when the
#                 update needs the whole test (`upgrade-package.py risk`).
#
# Exit status: 0 when every check passes, 1 when one fails, 2 on a usage
# error or when it cannot list the files the package reads.
set -uo pipefail

if [ $# -lt 2 ]; then
  sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//' >&2
  exit 2
fi

cd "$(git rev-parse --show-toplevel)" || exit 2
pkgdir="${1%/}"
old="$2"
base="${3:-$(git merge-base HEAD origin/main)}"
logs="$(mktemp -d -t check-bump.XXXXXX)"
fail=0
nix=(nix --extra-experimental-features 'nix-command flakes pipe-operators')

if [ ! -d "$pkgdir" ]; then
  echo "check-bump: '$pkgdir' is not a folder in this repository." >&2
  exit 2
fi

say() { printf '%-6s %s\n' "$1" "$2"; }

# Paths that keep old versions and digests as a record: release history,
# problem logs, design notes, and recorded test fixtures. The docs' command
# output is left out too, because the release regenerates it.
history=(':!changes' ':!CHANGELOG.md' ':!housekeeping' ':!discussions' ':!*/tests/fixtures/*' ':!docs/src/command-output')

# Run one check with its output in a log file, and print its last lines
# when it fails.
run() {
  local name="$1" log
  shift
  log="$logs/${name// /-}.log"
  if "$@" >"$log" 2>&1; then
    say ok "$name"
  else
    say FAIL "$name (full output: $log)"
    grep -vE '^(trace:|warning: Git tree)' "$log" | tail -8 | sed 's/^/         /'
    fail=1
  fi
}

if [ -z "$(git status --porcelain)" ]; then
  say ok "working tree is clean"
else
  say FAIL "working tree has uncommitted changes"
  git status --short | head -5 | sed 's/^/         /'
  fail=1
fi

# A package can take its version from a file in another package's folder,
# such as loki-logs from clickhouse-logs/vector-agent.nix. Those files
# count as the package's own.
if ! listed=$(python3 .github/bump/package_files.py "$pkgdir"); then
  echo "check-bump: could not list the files '$pkgdir' reads from other packages." >&2
  exit 2
fi
read_files=()
[ -z "$listed" ] || mapfile -t read_files <<<"$listed"
files=("$pkgdir" "${read_files[@]}")

if git diff --quiet "$base" HEAD -- "${files[@]}"; then
  if [ "${#read_files[@]}" -gt 0 ]; then
    say FAIL "$pkgdir and the files it reads from other packages have not changed since $base:"
    printf '         %s\n' "${read_files[@]}"
  else
    say FAIL "$pkgdir has not changed since $base"
  fi
  fail=1
elif git diff --quiet "$base" HEAD -- "$pkgdir"; then
  say ok "package changed, in files it reads from other packages:"
  git diff --name-only "$base" HEAD -- "${read_files[@]}" | sed 's/^/         /'
else
  say ok "package changed"
fi

# An image digest that the package dropped must not remain anywhere.
old_digests=$(git grep -hoE 'sha256:[0-9a-f]{64}' "$base" -- "${files[@]}" | sort -u)
new_digests=$(git grep -hoE 'sha256:[0-9a-f]{64}' HEAD -- "${files[@]}" | sort -u)
stale=0
for digest in $old_digests; do
  grep -qxF "$digest" <<<"$new_digests" && continue
  hits=$(git grep -lF "$digest" HEAD -- . "${history[@]}" | sed 's/^HEAD://')
  if [ -n "$hits" ]; then
    stale=1
    say FAIL "old image digest ${digest:0:19}... is still in:"
    sed 's/^/         /' <<<"$hits"
  fi
done
if [ "$stale" = 0 ]; then say ok "no old image digest remains"; else fail=1; fi

# An image option whose default tag moved must pin a new digest too. A tag
# built from the version moves by itself, and the old digest would keep the
# old image running.
level=$(basename "$(dirname "$pkgdir")")
[ "$level" = experimental ] || level=stable
name=$(basename "$pkgdir")
images_of='tree: (import (tree + "/kix/packages/default-images.nix") { inherit lib; }).'"$level"'."'"$name"'" or [ ]'
if same=$("${nix[@]}" eval --impure --raw --expr "
  let
    lib = (builtins.getFlake (toString ./.)).inputs.nixpkgs.lib;
    imagesOf = $images_of;
    tree = rev: builtins.fetchGit { url = toString ./.; inherit rev; };
    before = builtins.listToAttrs (map (i: lib.nameValuePair i.path i) (imagesOf (tree \"$(git rev-parse "$base")\")));
    kept = builtins.filter (
      i: before ? \${i.path} && i.digest != null && i.digest == before.\${i.path}.digest && i.tag != before.\${i.path}.tag
    ) (imagesOf (tree \"$(git rev-parse HEAD)\"));
  in
  lib.concatMapStrings (i: \"\${i.path}: tag \${before.\${i.path}.tag} -> \${i.tag}, digest \${i.digest}\n\") kept
" 2>"$logs/moved-tags.log"); then
  if [ -z "$same" ]; then
    say ok "every image whose tag moved pins a new digest"
  else
    say FAIL "these images moved their tag and kept the old digest:"
    sed 's/^/         /' <<<"${same%$'\n'}"
    fail=1
  fi
else
  say FAIL "could not compare the default images (full output: $logs/moved-tags.log)"
  tail -8 "$logs/moved-tags.log" | sed 's/^/         /'
  fail=1
fi

if git diff --name-only --diff-filter=A "$base" HEAD -- changes/ | grep -q .; then
  say ok "change record added"
else
  say FAIL "no new file under changes/"
  fail=1
fi
run "change records valid" scripts/change-records.py check

# The same nixfmt and deadnix checks as .github/workflows/lint.yml, on the
# Nix files the bump changed, with the tools from this flake's locked
# nixpkgs. Another nixfmt version formats some files differently.
mapfile -d '' changed_nix < <(git diff -z --name-only --diff-filter=AM "$base" HEAD -- '*.nix' ':!docs/src/snippets/**')
wait "$!" || { say FAIL "git could not list the Nix files the bump changed"; fail=1; }
if [ "${#changed_nix[@]}" -gt 0 ]; then
  run "nix files formatted" "${nix[@]}" shell --inputs-from . nixpkgs#nixfmt -c nixfmt --check "${changed_nix[@]}"
  run "no dead nix code" "${nix[@]}" run --inputs-from . nixpkgs#deadnix -- --fail --no-lambda-pattern-names "${changed_nix[@]}"
else
  say skip "nix files formatted (the bump changed none)"
fi

if [ -d "$pkgdir/crds" ] || [ -d "$pkgdir/rbac" ]; then
  if command -v uv >/dev/null; then uv=(uv); else uv=("${nix[@]}" shell --inputs-from . nixpkgs#uv -c uv); fi
  run "vendored CRDs and roles current" "${uv[@]}" run --frozen scripts/vendor-crds.py --check
else
  say skip "vendored CRDs and roles (the package vendors none)"
fi

system=$("${nix[@]}" eval --impure --raw --expr builtins.currentSystem)
run "library tests" "${nix[@]}" build ".#checks.$system.kix-lib-tests" --no-link

if [ -n "${4:-}" ]; then
  if scripts/upgrade-package.py check "$base" "$4" >"$logs/upgrade-test.log" 2>&1; then
    say ok "the upgrade test passed, and the change records say what it showed"
  else
    fail=1
  fi
  cat "$logs/upgrade-test.log"
fi

# List the places that still name the old version. Each needs a decision,
# so the list does not fail the check. A digit or dot before the version, or
# a digit after it, means a longer version, so 0.8.1 finds v0.8.1 and :0.8.1
# but not 10.8.1 or 0.8.10. Lock files and vendored CRDs name versions of
# other software. The CLI's sources and snapshots, and the CLAUDE*.md guides,
# name versions of Kix and sample versions, never a package's pin.
old_re=$(printf '%s' "$old" | sed 's/[][\\.*^$+?(){}|/]/\\&/g')
left=$(git grep -nP "(?<![0-9.])${old_re}(?![0-9])" HEAD -- . "${history[@]}" \
  ':!*.lock' ':!*/crds/*' ':!*.snap' ':!cli' ':!CLAUDE*.md' | sed 's/^HEAD://' | cut -c1-160)
if [ -n "$left" ]; then
  say review "'$old' still appears in $(wc -l <<<"$left") place(s). Update each one, or say why it stays:"
  head -25 <<<"$left" | sed 's/^/         /'
else
  say ok "'$old' appears nowhere else"
fi

echo
if [ "$fail" = 0 ]; then
  echo "check-bump: PASS"
else
  echo "check-bump: FAIL"
fi
exit "$fail"
