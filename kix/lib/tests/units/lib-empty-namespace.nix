# Tests which namespaces the build holds. The build is what the Activation
# reaches: a namespace the cluster names in `namespaces.<name>` belongs to it
# with everything set there, also when no instance is in it. The namespace of
# an inactive optional instance does not.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  k8s,
  mkCluster,
  manifests,
  ofKind,
  kixKeys,
  ...
}:

let
  package = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "app";
          data.key = "value";
        };
        root = self.cm;
      };
  };

  # Whether the Activation of `cluster` depends on `resource`.
  reaches =
    cluster: resource:
    let
      activation = builtins.head (ofKind "Activation" (manifests cluster));
    in
    lib.hasInfix (k8s.extractStoreHash resource.outPath) (
      activation.metadata.annotations.${kixKeys.dependsOn} or ""
    );

  declared = mkCluster [
    {
      namespaces.empty = {
        podSecurity = "baseline";
        resourceQuota.pods = "20";
        limitRange = [
          {
            type = "Container";
            default.memory = "128Mi";
          }
        ];
        networkPolicies.deny-all = {
          podSelector = { };
          policyTypes = [ "Ingress" ];
        };
      };
    }
  ];

  inactive = mkCluster [
    {
      instances.used.app = { inherit package; };
      instances.unused.app = {
        inherit package;
        optional = true;
      };
    }
  ];
in
{
  lib-empty-namespace-is-in-the-build =
    let
      ns = declared.namespaces.empty;
      missing = lib.attrNames (
        lib.filterAttrs (_: r: !(reaches declared r)) {
          inherit (ns) resource quota limits;
          policy = ns.netpols.deny-all;
        }
      );
    in
    missing == [ ] || throw "the Activation does not reach: ${toString missing}";

  lib-empty-namespace-of-an-inactive-instance-is-not =
    !(reaches inactive inactive.namespaces.unused.resource)
    || throw "the Activation reaches the namespace of an inactive instance";
}
