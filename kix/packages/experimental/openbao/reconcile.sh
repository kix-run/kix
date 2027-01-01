#!/bin/sh
# Applies the declared policies, Kubernetes auth roles, and secrets engines
# to OpenBao, logged in through the role that self-initialization bound to
# this Job's ServiceAccount. It deletes a policy or role that it wrote before
# and that is no longer declared. It lists, and leaves, the others that are
# not declared. It deletes no secrets engine.
#
# What it wrote is listed in its own policy, as comments: "# kix policy NAME"
# and "# kix role NAME". So the list is in every backup of OpenBao too.
#
# Inputs, from the ConfigMap mounted at $PWD:
#   reconcile.hcl            this Job's own policy
#   policies.txt, policy.<name>.hcl
#   roles.txt, role.<name>.json
#   mounts.txt               "<index> <path> <type>" per line, mount.<index>.json
set -eu

BAO_TOKEN=$(bao write -field=token auth/kubernetes/login \
  role="$RECONCILE_ROLE" jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token)
export BAO_TOKEN

declared() {
  while read -r name; do [ -z "$name" ] || echo "# kix policy $name"; done < policies.txt
  while read -r name; do [ -z "$name" ] || echo "# kix role $name"; done < roles.txt
}

# An earlier version of this Job wrote no list, and its policy did not let it
# read the policy. After any other error the list would be lost: stop.
if own=$(bao policy read "$RECONCILE_ROLE" 2>&1); then
  written=$(echo "$own" | grep -E '^# kix (policy|role) ' || true)
else
  case "$own" in
    *"Code: 403"*) written= ;;
    *)
      echo "$own" >&2
      exit 1
      ;;
  esac
fi

# Its own policy first: it grants the secrets engine paths declared now,
# which may differ from those self-initialization wrote. The old list stays
# in it until everything below is done, so that a second run can go on.
{
  cat reconcile.hcl
  declared
  echo "$written"
} | bao policy write "$RECONCILE_ROLE" -

while read -r name; do
  [ -n "$name" ] || continue
  bao policy write "$name" "policy.$name.hcl"
done < policies.txt

while read -r name; do
  [ -n "$name" ] || continue
  bao write "auth/kubernetes/role/$name" "@role.$name.json"
done < roles.txt

while read -r index path type; do
  [ -n "$index" ] || continue
  if existing=$(bao read -field=type "sys/mounts/$path" 2>/dev/null); then
    if [ "$existing" != "$type" ]; then
      echo "reconcile: secrets engine $path is of type $existing in OpenBao and declared as $type; move or disable it in OpenBao, or change secretsEngines.\"$path\".type" >&2
      exit 1
    fi
    echo "reconcile: secrets engine $path exists ($type); its options are not changed"
  else
    bao write "sys/mounts/$path" "@mount.$index.json"
  fi
done < mounts.txt

# Delete what this Job wrote before and is no longer declared. Roles first:
# without its role, no program can sign in for a new token.
remove() { # KIND PATH
  echo "$written" | while read -r _ _ kind name; do
    [ "$kind" = "$1" ] || continue
    if declared | grep -qxF "# kix $kind $name"; then continue; fi
    # OpenBao refuses to delete its own policy `default`.
    [ "$kind $name" != "policy default" ] || continue
    bao delete "$2/$name"
    echo "reconcile: deleted $kind $name, which is no longer declared"
  done
}
remove role auth/kubernetes/role
remove policy sys/policies/acl
{
  cat reconcile.hcl
  declared
} | bao policy write "$RECONCILE_ROLE" -

# Drift: what OpenBao holds beyond the declaration. A failed listing is
# reported and does not fail the Job.
declared_policies=" root default $RECONCILE_ROLE $(tr '\n' ' ' < policies.txt) "
if policies=$(bao policy list); then
  for p in $policies; do
    case "$declared_policies" in
      *" $p "*) ;;
      *) echo "reconcile: policy $p exists in OpenBao, is not declared, and is not in the list of what this Job wrote, so this Job leaves it" ;;
    esac
  done
else
  echo "reconcile: could not list policies" >&2
fi

declared_roles=" $RECONCILE_ROLE $(tr '\n' ' ' < roles.txt) "
if roles=$(bao list -format=json auth/kubernetes/role | tr -d '[]",'); then
  for r in $roles; do
    case "$declared_roles" in
      *" $r "*) ;;
      *) echo "reconcile: Kubernetes auth role $r exists in OpenBao, is not declared, and is not in the list of what this Job wrote, so this Job leaves it" ;;
    esac
  done
else
  echo "reconcile: could not list Kubernetes auth roles" >&2
fi

# A change of the unseal key. OpenBao encrypts its stored keys with the
# current key when a pod becomes the leader, and only if it has a recovery
# key. Without these two steps the previous key must never be removed.
if [ -n "$PREVIOUS_KEY_ID" ]; then
  # A standby keeps saying that there is no recovery key until it restarts.
  leader=$(bao read -field=leader_address sys/leader)
  if [ "$(bao read -address="$leader" -field=n sys/seal-status)" = "0" ]; then
    echo "reconcile: OpenBao has no recovery key, so it still needs the previous unseal key \"$PREVIOUS_KEY_ID\". Keep previousUnsealKey. Make the recovery key as the package's notes say (\"Recovery key\"), then delete the Job $INSTANCE-reconcile and deploy again." >&2
    exit 1
  fi
  # Only the leader has an active_time: when it became the leader. It then
  # tries at once to encrypt the keys.
  before=$(bao read -address="$leader" -field=active_time sys/leader)
  bao operator step-down -address="$leader"
  left=60
  while :; do
    leader=$(bao read -field=leader_address sys/leader 2>/dev/null) || leader=
    if [ -n "$leader" ] &&
      now=$(bao read -address="$leader" -field=active_time sys/leader 2>/dev/null) &&
      [ "$now" != "$before" ]; then
      break
    fi
    left=$((left - 1))
    if [ "$left" = 0 ]; then
      echo "reconcile: no pod has become the leader since this Job asked for a new one. Keep previousUnsealKey, and check the pods' logs." >&2
      exit 1
    fi
    sleep 1
  done
  pod=${leader#https://}
  pod=${pod%%.*}
  echo "reconcile: $pod is the leader since $now. OpenBao does not show whether it encrypted its keys with the current unseal key. Before you remove previousUnsealKey, check its log: if it says \"post-unseal upgrade seal keys failed\" after that time, keep previousUnsealKey."
fi
