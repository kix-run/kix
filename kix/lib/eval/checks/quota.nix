# Fail the build when the minimum usage in a namespace exceeds any of its
# unscoped ResourceQuotas, or when a container leaves unset a CPU or memory
# value one of them limits (`eval/quota.nix`). Checked quotas include
# `namespaces.<ns>.resourceQuota` (or the quota from a consumer's platform
# interface) and any ResourceQuota rendered by an instance in the namespace
# without `scopes` or `scopeSelector`.
{ lib, k8s }:

let
  inherit (import ../../core/util.nix { inherit lib; }) plain;
  quotaCheck = import ../quota.nix { inherit lib; };
in
{
  # The namespaces the cluster renders, without sentinel namespaces.
  realNsNames,
  # The sealed resources of every active instance, each store path once.
  resources,
  # The cluster's Namespace bundles (`mkNamespace`), by name.
  nsResources,
  # Return a namespace's settings after a platform interface stamped them.
  namespaceConfig,
  # Whether the cluster consumes a platform interface.
  isConsumer,
  # `cluster.capabilities.fillsContainerRequests` and `cluster.defaultLimits`.
  fillsContainerRequests,
  defaultLimits,
}:
let
  # Group the resources by the namespace each object is in. An instance can
  # build objects in another namespace with `scope.forNamespace`, and they
  # count against that namespace.
  sealedByNamespace = builtins.groupBy (r: plain (r.rawManifest.metadata.namespace or "")) (
    builtins.filter (r: r ? rawManifest) resources
  );
  ofNamespace =
    nsName:
    let
      sealed = sealedByNamespace.${nsName} or [ ];
      ownLimits = nsResources.${nsName}.limits or null;
      nsManifests =
        map (r: r.rawManifest) sealed ++ lib.optional (ownLimits != null) ownLimits.rawManifest;
      own = (namespaceConfig nsName).resourceQuota or null;
      quotas =
        lib.optional (own != null) {
          name = "${nsName}-quota";
          hard = own;
        }
        ++
          map
            (m: {
              name = plain m.metadata.name;
              hard = m.spec.hard or { };
            })
            (
              builtins.filter (
                m:
                (m.kind or "") == "ResourceQuota"
                && !((m.spec or { }) ? scopes)
                && !((m.spec or { }) ? scopeSelector)
              ) nsManifests
            );
    in
    lib.optionals (quotas != [ ]) (
      quotaCheck.unsetRefusals {
        namespace = nsName;
        inherit quotas;
        resources = nsManifests;
        filledRequests = fillsContainerRequests;
        inherit defaultLimits;
        # A consumer's namespace takes its LimitRange from the platform, or
        # from its own option when the platform sets none, so the message
        # names both.
        limitRangeOption =
          if !isConsumer then
            "`namespaces.${nsName}.limitRange`"
          else
            "`namespaces.${nsName}.limitRange` (if the platform does not set one) or `limitRange` in the platform's `consumers.<consumer>.namespaces` entry for \"${nsName}\"";
      }
      ++ quotaCheck.refusals {
        namespace = nsName;
        inherit quotas;
        resources = nsManifests;
        # Pass every custom resource, so the refusal can list the ones whose
        # kind declares no `usesAtLeast`. A kind in a known CRD group
        # (`core/api-groups.json`), such as a VolumeSnapshot, still counts
        # when it declares one.
        customResources =
          map
            (r: {
              manifest = r.rawManifest;
              usesAtLeast = r._build.kind.usesAtLeast or null;
            })
            (
              builtins.filter (
                r:
                (
                  (r._build.kind.usesAtLeast or null) != null
                  || k8s.facts.isForeignGroup (plain (r.rawManifest.apiVersion or ""))
                )
              ) sealed
            );
      }
    );
in
map (refusal: { assertion = false; } // refusal) (builtins.concatMap ofNamespace realNsNames)
