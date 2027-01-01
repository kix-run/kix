# Tests for the `vcluster` flavour, for a cluster definition that deploys
# into a virtual cluster: what it refuses, which policies it writes, and how
# a volume names the host's StorageClass.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  containerBase,
  ...
}:

let
  flavor = import ../../flavors/vcluster.nix;

  # Return a package with one workload of kind `builder`, `podSpec` merged
  # into its pods.
  workload = builder: podSpec: {
    meta.version = "test";
    meta.network.intents.api.egress = [ { to = "apiserver"; } ];
    build =
      { self, scope, ... }:
      {
        app = scope.${builder} {
          name = "web";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec = {
                containers = [
                  (
                    {
                      name = "web";
                      image = "example/web:1";
                    }
                    // containerBase
                  )
                ];
              }
              // podSpec;
            };
          };
        };
        root = self.app;
      };
  };

  clusterWith =
    settings: package:
    mkCluster [
      flavor
      { instances.app.web = { inherit package; }; }
      settings
    ];

  deployment = workload "mkDeployment" { };
  enforced = {
    networkPolicy.enable = true;
    cluster.flavor.vcluster.networkPolicySync = true;
  };
  policies = ofKind "NetworkPolicy" (manifests (clusterWith enforced deployment));
in
{
  flavor-vcluster-builds-a-deployment =
    byName "web" (ofKind "Deployment" (manifests (clusterWith { } deployment))) != null;

  # vCluster copies no policy to the host unless told to.
  flavor-vcluster-refuses-policy-nobody-enforces =
    evalFails (clusterWith { networkPolicy.enable = true; } deployment)
    && !(evalFails (clusterWith enforced deployment));

  # vCluster never copies a CiliumNetworkPolicy, so every policy is a
  # standard one.
  flavor-vcluster-writes-standard-policies =
    let
      all = manifests (clusterWith enforced deployment);
    in
    byName "app-default-deny" policies != null && lib.all (m: !(lib.hasPrefix "Cilium" m.kind)) all
    || throw "kinds: ${builtins.toJSON (map (m: m.kind) all)}";

  # No rule inside can name the API server, so its egress rule matches an
  # address nobody uses, and no rule opens the internet instead.
  flavor-vcluster-apiserver-rule-opens-nothing =
    let
      cidrs = lib.concatMap (
        p:
        lib.concatMap (r: map (t: t.ipBlock.cidr) (lib.filter (t: t ? ipBlock) (r.to or [ ]))) (
          p.spec.egress or [ ]
        )
      ) policies;
    in
    lib.unique cidrs == [ "192.0.2.0/24" ] || throw "egress ranges: ${builtins.toJSON cidrs}";

  flavor-vcluster-refuses-daemonset = evalFails (clusterWith { } (workload "mkDaemonSet" { }));
  flavor-vcluster-refuses-host-network = evalFails (
    clusterWith { } (workload "mkDeployment" { hostNetwork = true; })
  );

  # The class is imported only when the cluster names one.
  flavor-vcluster-storage-class =
    let
      storageOf =
        settings:
        byName "platform-storage" (ofKind "PackageInstance" (manifests (clusterWith settings deployment)));
    in
    storageOf { } == null && storageOf { cluster.flavor.vcluster.storageClassName = "fast"; } != null;
}
