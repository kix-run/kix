# Tests for `networkPolicy.namespaces`, which limits generated network
# policy to the listed namespaces. `baseInstances` has `appns/app` calling
# `dbns/db`, so listing one namespace or the other puts each side of that
# edge out of scope in turn.

{
  lib,
  mkCluster,
  baseInstances,
  netpolOn,
  manifests,
  ofKind,
  namesOf,
  hasName,
  byName,
  evalFails,
  kixKeys,
  ...
}:

let
  # Reports whether the instance sees `scope.networkPolicyEnforcer`.
  probePackage = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "enforcer-probe";
          extra.data.enforcer = if scope.networkPolicyEnforcer == null then "unset" else "set";
        };
        root = self.cm;
      };
  };

  probes = {
    instances.appns.probe.package = probePackage;
    instances.dbns.probe.package = probePackage;
  };

  scopedTo =
    namespaces:
    manifests (mkCluster [
      baseInstances
      netpolOn
      probes
      { networkPolicy.namespaces = namespaces; }
    ]);

  policies = ms: ofKind "CiliumNetworkPolicy" ms;
  namespaceOf = m: m.metadata.namespace or null;
  probeIn =
    ns: ms:
    (lib.findFirst (m: namespaceOf m == ns) null (
      builtins.filter (m: (m.metadata.name or "") == "enforcer-probe") ms
    )).data.enforcer;
in
{
  # The caller is in scope: its egress to the out-of-scope target is
  # written, and the target's namespace gets no policy at all.
  netpol-namespaces-caller-in-scope =
    let
      ms = scopedTo [ "appns" ];
      cnps = policies ms;
    in
    (
      hasName "app-deployment-app-egress" cnps
      && hasName "appns-default-deny" cnps
      && !(builtins.any (m: namespaceOf m == "dbns") cnps)
      && probeIn "appns" ms == "set"
      && probeIn "dbns" ms == "unset"
    )
    || throw "caller in scope: ${builtins.toJSON (namesOf cnps)}";

  # The target is in scope: its ingress from the out-of-scope caller is
  # written in its own namespace, and the caller gets no egress policy.
  netpol-namespaces-target-in-scope =
    let
      ms = scopedTo [ "dbns" ];
      cnps = policies ms;
      callerIngress = byName "appns-app-deployment-app-to-db-ingress" cnps;
    in
    (
      callerIngress != null
      && namespaceOf callerIngress == "dbns"
      && hasName "dbns-default-deny" cnps
      && !(builtins.any (m: namespaceOf m == "appns") cnps)
      && probeIn "appns" ms == "unset"
    )
    || throw "target in scope: ${builtins.toJSON (namesOf cnps)}";

  # A namespace out of scope builds to the same manifests as it does with
  # network policy off. Only the order annotation differs: the caller still
  # waits for the ingress rule written for it in the namespace in scope.
  netpol-namespaces-out-of-scope-matches-off =
    let
      unordered =
        m:
        m
        // {
          metadata = m.metadata // {
            annotations = removeAttrs (m.metadata.annotations or { }) [ kixKeys.dependsOn ];
          };
        };
      outside = ms: map unordered (builtins.filter (m: namespaceOf m != "dbns") ms);
      scoped = outside (scopedTo [ "dbns" ]);
      off = outside (
        manifests (mkCluster [
          baseInstances
          netpolOn
          probes
          { networkPolicy.enable = lib.mkForce false; }
        ])
      );
    in
    (builtins.toJSON scoped == builtins.toJSON off)
    || throw "out of scope differs from off: ${
      builtins.toJSON {
        scoped = namesOf scoped;
        off = namesOf off;
      }
    }";

  # An empty list writes no policy, and leaving the option unset keeps
  # every namespace in scope.
  netpol-namespaces-empty-and-unset =
    let
      none = policies (scopedTo [ ]);
      every = policies (scopedTo null);
    in
    (none == [ ] && hasName "appns-default-deny" every && hasName "dbns-default-deny" every)
    || throw "empty or unset: ${builtins.toJSON (namesOf none)}";

  # A name that is not a namespace of the cluster is refused, so a typo
  # cannot leave a namespace without the policy it was meant to get.
  netpol-namespaces-unknown-refused =
    (evalFails (mkCluster [
      baseInstances
      netpolOn
      { networkPolicy.namespaces = [ "apns" ]; }
    ]))
    || throw "unknown namespace in networkPolicy.namespaces was accepted";

  # A platform intent is written only when the pods it selects are in
  # scope. A clusterwide intent without `targetNamespace` selects every
  # namespace, so a scoped cluster refuses it.
  netpol-namespaces-platform-intents =
    let
      withIntents =
        intents:
        mkCluster [
          baseInstances
          netpolOn
          {
            networkPolicy.namespaces = [ "appns" ];
            networkPolicy.platformIntents = intents;
          }
        ];
      cnps = policies (
        manifests (withIntents {
          inside.namespace = "appns";
          outside.namespace = "dbns";
        })
      );
    in
    (
      hasName "inside" cnps
      && !(hasName "outside" cnps)
      && evalFails (withIntents {
        everywhere.scope = "clusterwide";
      })
      # A clusterwide intent ignores `namespace`, so it still selects pods
      # in every namespace.
      && evalFails (withIntents {
        everywhere = {
          scope = "clusterwide";
          namespace = "appns";
        };
      })
      && !(evalFails (withIntents {
        elsewhere = {
          scope = "clusterwide";
          targetNamespace = "dbns";
        };
      }))
    )
    || throw "platform intents: ${builtins.toJSON (namesOf cnps)}";
}
