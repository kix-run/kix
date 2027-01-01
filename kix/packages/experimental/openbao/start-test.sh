#!/bin/sh
# Runs start.sh with stand-ins for `bao` and `wget`, and checks which starts
# load the initialize stanza. The flake check `openbao-scripts` runs it.
#
# usage: start-test.sh <start.sh>
set -eu

start=$1
w=$(mktemp -d)
mkdir "$w/bin" "$w/account" "$w/data"
PATH=$w/bin:$PATH
export PATH

cat > "$w/bin/bao" <<'BAO'
#!/bin/sh
case "$*" in *init.json*) echo "initializes" ;; *) echo "does not initialize" ;; esac
BAO
# Answers as the API server does for a claim: found, or the code in $ANSWER.
cat > "$w/bin/wget" <<'WGET'
#!/bin/sh
[ "$ANSWER" != found ] || exit 0
echo "wget: server returned error: HTTP/1.1 $ANSWER" >&2
exit 1
WGET
chmod +x "$w/bin/bao" "$w/bin/wget"
echo ca > "$w/account/ca.crt"
echo secrets > "$w/account/namespace"

failed=0
# expect <result> <what the case is> <pod> <peer claim> <answer> <volume> <token>
expect() {
  rm -f "$w/data/vault.db" "$w/message"
  [ "$6" = new ] || : > "$w/data/vault.db"
  if [ "$7" = token ]; then echo token > "$w/account/token"; else rm -f "$w/account/token"; fi
  if out=$(CONFIG_DIR=/config INIT_DIR=/init DATA_DIR=$w/data ACCOUNT_DIR=$w/account \
    TERMINATION_LOG=$w/message SELF_INIT=true POD_NAME=$3 PEER_CLAIM=$4 ANSWER=$5 sh "$start" 2>&1); then
    result=$(echo "$out" | tail -n 1)
  else
    result=stops
  fi
  [ "$result" = "$1" ] || { echo "FAILED $2: expected '$1', got '$result': $out"; failed=1; }
}
# says <yes|no>: whether the last start left the text for a failed first start.
says() {
  said=no
  if [ -e "$w/message" ]; then
    said=yes
    for part in "self-initialization failed: refusing to unseal" "the volume holds no secrets" \
      "Delete the claim data-bao-0 and this pod" "After any other error, keep the claim"; do
      grep -qF "$part" "$w/message" || { echo "FAILED the text lacks '$part'"; failed=1; }
    done
  fi
  [ "$said" = "$1" ] || { echo "FAILED the text for a failed first start: expected $1, got $said"; failed=1; }
}

claim=data-bao-1
missing="404 Not Found"
expect "initializes" "the first start of three pods" bao-0 $claim "$missing" new token
says no
expect "initializes" "a pod stopped during its first start" bao-0 $claim "$missing" used token
says yes
expect "does not initialize" "a lost volume beside an existing cluster" bao-0 $claim found new token
says no
expect "does not initialize" "an ordinary restart" bao-0 $claim found used token
says no
expect "stops" "a lost volume, and the API server refuses" bao-0 $claim "403 Forbidden" new token
expect "does not initialize" "a restart, and the API server refuses" bao-0 $claim "403 Forbidden" used token
says no
expect "stops" "a new volume and no token" bao-0 $claim "$missing" new none
expect "initializes" "the first start of a single pod" bao-0 "" "$missing" new token
says no
expect "initializes" "a restart of a single pod" bao-0 "" "$missing" used token
says yes
expect "stops" "a single pod, a new volume and no token" bao-0 "" "$missing" new none
expect "does not initialize" "the second pod" bao-1 $claim "$missing" new token
exit $failed
