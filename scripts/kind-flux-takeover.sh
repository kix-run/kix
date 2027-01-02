#!/usr/bin/env bash
# Test on kind that the flux package takes over an installation by the Helm
# chart `flux2`: no CustomResourceDefinition and no Flux object is deleted, and
# no pod that Flux deployed restarts.
#
# usage: scripts/kind-flux-takeover.sh [same|chart|old]
#
#   same   (default) the chart runs the images of the Flux release the
#          package installs, so the takeover changes no version.
#   chart  the newest chart as it comes, which can be an older Flux.
#   old    a chart with Flux 2.6. Its definitions list API versions as stored
#          that Flux has dropped since. The deploy must stop and change
#          nothing. The test then goes through a chart with Flux 2.8 and the
#          chart's migration Job, and takes that one over.
#
# Each run ends with a control: a change in the Kustomization that must restart
# the pods, which shows that the comparison would have seen a restart.
#
# It needs kind, kubectl, helm, jq, nix, and internet access. KIX names the
# kix program (default: this checkout's own). The cluster is deleted at the end
# unless KEEP=1.
set -euo pipefail

mode=${1:-same}
case "$mode" in
  same | chart) chart=2.20.0 ;;
  old) chart=2.16.4 ;;
  *) sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2 ;;
esac
via=2.18.4 # Flux 2.8

cd "$(git rev-parse --show-toplevel)"
kix=${KIX:-$(nix build --no-link --print-out-paths .#kix)/bin/kix}
name=kix-flux-takeover-$mode
work=$(mktemp -d)
export KUBECONFIG=$work/kubeconfig
finish() {
  [ "${KEEP:-}" = 1 ] && echo "kept: KUBECONFIG=$KUBECONFIG" && return
  kind delete cluster --name "$name" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap finish EXIT

say() { echo "== $*"; }
die() { echo "FAILED: $*" >&2; exit 1; }
deploy() { "$kix" --no-color deploy flux-takeover --context "kind-$name" -y "$@" 2>&1; }
helm_flux() { # VERSION [FLAG...]
  local version=$1
  shift
  helm upgrade --install flux flux2 --repo https://fluxcd-community.github.io/helm-charts \
    --version "$version" --namespace flux-system --create-namespace --wait --timeout 5m "$@" >/dev/null
}

# The image tags of the release, as the chart's values name the controllers.
release_tags() {
  nix eval --json --file kix/packages/experimental/flux/release.nix controllers | jq -r '
    {sourceController: "sourceController", kustomizeController: "kustomizeController",
     helmController: "helmController", notificationController: "notificationController",
     imageReflectorController: "imageReflectionController",
     imageAutomationController: "imageAutomationController"} as $names
    | to_entries[] | select($names[.key]) | "--set\n\($names[.key]).tag=\(.value.tag)"'
}

pods() {
  for ns in web chart; do
    kubectl -n "$ns" get pods -o json | jq -r '
      .items[] | "\(.metadata.namespace)/\(.metadata.name) \(.metadata.uid) restarts=\([.status.containerStatuses[]?.restartCount] | add)"'
  done | sort
}
definitions() {
  kubectl get crd -o json | jq -r '.items[] | select(.spec.group | endswith("fluxcd.io")) | "\(.metadata.name) \(.metadata.uid)"' | sort
}
objects() {
  kubectl get gitrepositories,ocirepositories,kustomizations,helmreleases,imagerepositories -A -o json |
    jq -r '.items[] | "\(.kind)/\(.metadata.namespace)/\(.metadata.name) \(.metadata.uid)"' | sort
}
release_revision() { kubectl -n apps get helmrelease podinfo -o jsonpath='{.status.history[0].version}'; }
ready() {
  kubectl -n apps wait --for=condition=Ready --timeout=180s \
    gitrepository/podinfo kustomization/podinfo ocirepository/podinfo helmrelease/podinfo >/dev/null
}
# Ask Flux to look at the objects again, and wait until it has.
reconcile() {
  local now kind
  now=$(date -u +%FT%TZ)
  for kind in gitrepository ocirepository kustomization helmrelease; do
    kubectl -n apps annotate --overwrite "$kind/podinfo" "reconcile.fluxcd.io/requestedAt=$now" >/dev/null
    kubectl -n apps wait --for=jsonpath='{.status.lastHandledReconcileAt}'="$now" --timeout=120s "$kind/podinfo" >/dev/null
  done
  ready
}
same() { # WHAT BEFORE AFTER
  diff <(echo "$2") <(echo "$3") >"$work/diff" || { cat "$work/diff"; die "$1 changed"; }
  echo "the same: $1 ($(echo "$2" | wc -l))"
}

say "cluster, and Flux by the chart $chart"
kind create cluster --name "$name" --kubeconfig "$KUBECONFIG" -q
if [ "$mode" = same ]; then
  mapfile -t tags < <(release_tags)
  helm_flux "$chart" "${tags[@]}"
else
  helm_flux "$chart"
fi
kubectl -n flux-system get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image}{"\n"}{end}'

say "Flux deploys podinfo from Git and from a chart"
for ns in apps web chart; do kubectl create namespace "$ns" >/dev/null; done
kubectl apply -f - >/dev/null <<EOF
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata: { name: podinfo, namespace: apps }
spec:
  interval: 10m
  url: https://github.com/stefanprodan/podinfo
  ref: { tag: 6.11.0 }
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: { name: podinfo, namespace: apps }
spec:
  interval: 10m
  path: ./kustomize
  prune: true
  wait: true
  targetNamespace: web
  sourceRef: { kind: GitRepository, name: podinfo }
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata: { name: podinfo, namespace: apps }
spec:
  interval: 10m
  url: oci://ghcr.io/stefanprodan/charts/podinfo
  ref: { tag: 6.11.0 }
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: { name: podinfo, namespace: apps }
spec:
  interval: 10m
  releaseName: podinfo
  targetNamespace: chart
  chartRef: { kind: OCIRepository, name: podinfo }
EOF
ready

if [ "$mode" = old ]; then
  say "the old stored versions stop the deploy, which changes nothing"
  kubectl get crd -o json | jq -r '.items[] | select(.spec.group | endswith("fluxcd.io")) | "\(.metadata.name): \(.status.storedVersions | join(", "))"'
  before=$(kubectl -n flux-system get deploy,crd,clusterrolebinding -o json | jq -S '[.items[] | [.kind, .metadata.name, .metadata.uid, .metadata.generation]]')
  if deploy --force-conflicts >"$work/refused"; then die "the deploy went through"; fi
  grep -B1 'storedVersions' "$work/refused" || die "the message does not name storedVersions"
  after=$(kubectl -n flux-system get deploy,crd,clusterrolebinding -o json | jq -S '[.items[] | [.kind, .metadata.name, .metadata.uid, .metadata.generation]]')
  same "what the refused deploy found" "$before" "$after"

  say "through the chart $via with its migration Job"
  helm_flux "$via" --set crds.migration.enabled=true
  # The Job runs before the new definitions arrive. The image kinds have their
  # new version only from then on, so they need the Job of a second upgrade.
  helm_flux "$via" --set crds.migration.enabled=true
  ready
  kubectl get crd -o json | jq -r '.items[] | select(.spec.group | endswith("fluxcd.io")) | "\(.metadata.name): \(.status.storedVersions | join(", "))"'
fi

pods0=$(pods) definitions0=$(definitions) objects0=$(objects) revision0=$(release_revision)
[ "$(echo "$pods0" | wc -l)" -ge 3 ] || die "fewer than three application pods: $pods0"

say "the takeover"
if deploy >"$work/conflicts"; then die "the first deploy met no conflict"; fi
grep -i -m3 'conflict' "$work/conflicts" || die "the refusal names no conflict"
deploy --force-conflicts >"$work/deploy" || { tail -60 "$work/deploy"; die "the takeover"; }
grep -E '^(Plan|Deploy complete)' "$work/deploy" || true
kubectl -n flux-system get deploy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[0].image}{" ready="}{.status.readyReplicas}{"\n"}{end}'
reconcile

same "the pods that Flux deployed" "$pods0" "$(pods)"
same "the definitions" "$definitions0" "$(definitions)"
same "the Flux objects" "$objects0" "$(objects)"
same "the revision of the Helm release" "$revision0" "$(release_revision)"

say "the release record goes, and what the chart leaves behind"
kubectl -n flux-system delete secret -l owner=helm,name=flux
kubectl -n flux-system get networkpolicy -o name
reconcile
deploy | grep -E '^(Plan|Deploy complete)|unchanged' || true
same "the pods that Flux deployed" "$pods0" "$(pods)"

say "control: a change in the Kustomization must restart its pods"
kubectl -n apps patch kustomization podinfo --type merge -p '{"spec":{"patches":[{"target":{"kind":"Deployment"},"patch":"- op: add\n  path: /spec/template/metadata/annotations/control\n  value: \"1\""}]}}' >/dev/null
for _ in $(seq 60); do
  [ "$(pods | grep '^web/')" != "$(echo "$pods0" | grep '^web/')" ] && echo "restarted, as it must" && echo "PASS: $mode" && exit 0
  sleep 2
done
die "the control change restarted no pod, so this test would not see a restart"
