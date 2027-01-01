#!/bin/sh
# Runs reconcile.sh with a stand-in for `bao` that keeps policies and roles as
# files, and checks what the Job deletes, and when a key change may go on.
# The flake check `openbao-scripts` runs it.
#
# usage: reconcile-test.sh <reconcile.sh>
set -eu

reconcile=$1
w=$(mktemp -d)
mkdir "$w/bin" "$w/config" "$w/policy" "$w/role"
PATH=$w/bin:$PATH
export PATH w

# $FAIL: the arguments of a command that fails, and the error it gives.
cat > "$w/bin/bao" <<'BAO'
#!/bin/sh
if [ -n "${FAIL:-}" ] && [ "$*" = "$FAIL" ]; then
  echo "$ERROR" >&2
  exit 2
fi
case "$*" in
  "write -field=token auth/kubernetes/login "*) echo token ;;
  "policy read "*) cat "$w/policy/$3" ;;
  "policy write "*" -") cat > "$w/policy/$3" ;;
  "policy write "*) cp "$4" "$w/policy/$3" ;;
  "policy list") ls "$w/policy" ;;
  "write auth/kubernetes/role/"*) : > "$w/role/${2##*/}" ;;
  "delete auth/kubernetes/role/"*) rm -f "$w/role/${2##*/}" ;;
  "delete sys/policies/acl/"*) rm -f "$w/policy/${2##*/}" ;;
  "list -format=json auth/kubernetes/role") ls "$w/role" ;;
  "read -field=leader_address sys/leader") echo "https://bao-1.bao-headless.x.svc:8200" ;;
  *" -field=n sys/seal-status") echo 1 ;;
  *" -field=active_time sys/leader")
    # After the step-down the old leader answers once more, then nobody does.
    [ -e "$w/asked" ] || { echo first; exit; }
    echo >> "$w/asked"
    case "$(wc -l < "$w/asked") $NEW_LEADER" in
      1\ *) echo first ;;
      2\ * | *no) exit 2 ;;
      *) echo second ;;
    esac
    ;;
  "operator step-down "*) : > "$w/asked" ;;
  *) echo "unexpected: bao $*" >&2; exit 9 ;;
esac
BAO
printf '#!/bin/sh\n' > "$w/bin/sleep"
chmod +x "$w/bin/bao" "$w/bin/sleep"
echo 'path "sys/policies/acl/*" {}' > "$w/config/reconcile.hcl"
: > "$w/config/mounts.txt"
cp "$w/config/reconcile.hcl" "$w/policy/kix-reconcile"

failed=0
# run <ok|stops> <what the case is> <names of the declared policies and roles>
run() {
  printf '%s\n' "$3" | tr ' ' '\n' > "$w/config/policies.txt"
  cp "$w/config/policies.txt" "$w/config/roles.txt"
  for n in $3; do : > "$w/config/policy.$n.hcl"; : > "$w/config/role.$n.json"; done
  result=ok
  (cd "$w/config" && RECONCILE_ROLE=kix-reconcile INSTANCE=bao PREVIOUS_KEY_ID=${CHANGE:-} \
    sh "$reconcile") > "$w/log" 2>&1 || result=stops
  [ "$result" = "$1" ] || { echo "FAILED $2: expected '$1', got '$result':"; cat "$w/log"; failed=1; }
}
# has <policies> <roles>: what OpenBao holds after the last run.
has() {
  got=
  for f in "$w"/policy/* "|" "$w"/role/*; do
    [ "${f##*/}" = kix-reconcile ] || got="$got${f##*/} "
  done
  [ "$got" = "$1 | $2 " ] || { echo "FAILED after the last run: expected '$1 | $2 ', got '$got'"; failed=1; }
}
says() { grep -qF "$1" "$w/log" || { echo "FAILED the log lacks '$1':"; cat "$w/log"; failed=1; }; }

: > "$w/role/by-hand"
: > "$w/policy/by-hand"
run ok "two are declared" "app more"
has "app by-hand more" "app by-hand more"
run ok "one is no longer declared" "app"
has "app by-hand" "app by-hand"
says "role by-hand exists"

run ok "two more" "app b c"
FAIL="delete auth/kubernetes/role/c" ERROR="Code: 500" run stops "a deletion fails" "app"
has "app b by-hand c" "app by-hand c"
run ok "the next run goes on" "app"
has "app by-hand" "app by-hand"

run ok "the built-in policy is declared" "app default"
run ok "the built-in policy is no longer declared" "app"
has "app by-hand default" "app by-hand"

run ok "two again" "app d"
FAIL="policy read kix-reconcile" ERROR="Code: 503" run stops "its list cannot be read" "app"
run ok "the list was not lost" "app"
has "app by-hand default" "app by-hand"
FAIL="policy read kix-reconcile" ERROR="Code: 403" run ok "the policy of an earlier version" "app"

CHANGE=1 NEW_LEADER=yes run ok "a key change" "app"
says "bao-1 is the leader since second."
rm "$w/asked"
CHANGE=1 NEW_LEADER=no run stops "a key change without a new leader" "app"
says "Keep previousUnsealKey"

[ "$failed" = 0 ] && echo "reconcile.sh: all cases pass"
exit "$failed"
