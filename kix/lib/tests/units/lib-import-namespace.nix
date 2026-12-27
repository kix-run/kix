# Tests for `kix.mkImport { from; namespace; }`: the address and the
# network policy follow the namespace of the object the import stands for, not
# the namespace of the import instance.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  k8s,
  eval,
  mkCluster,
  netpolOn,
  manifests,
  ofKind,
  kixKeys,
  ...
}:

let
  edges = import ../../eval/edges.nix { inherit lib k8s; };

  database = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        service = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "db";
          spec = {
            selector.app = "db";
            ports = [
              {
                name = "sql";
                port = 5432;
              }
            ];
          };
        };
        root = self.service;
      };
  };

  app = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        db,
        ...
      }:
      {
        deployment = scope.mkDeployment {
          name = "app";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec.containers = [
                {
                  name = "app";
                  image = "registry.example.com/app:1";
                  env = [
                    {
                      name = "DB_HOST";
                      value = db.out.fqdn;
                    }
                  ];
                }
              ];
            };
          };
        };
        root = self.deployment;
      };
  };

  clusterWith =
    importArgs:
    mkCluster [
      netpolOn
      {
        instances.platform.db.package = eval.mkImport ({ from = database; } // importArgs);
        instances.web.app.package = app;
      }
    ];

  # What the app gets: the address, and the namespaces its egress rules name.
  seenBy =
    cluster:
    let
      ms = manifests cluster;
      deployment = builtins.head (ofKind "Deployment" ms);
      egress = builtins.filter (m: lib.hasInfix "app-egress" m.metadata.name) (
        ofKind "CiliumNetworkPolicy" ms
      );
    in
    {
      host = (builtins.head (builtins.head deployment.spec.template.spec.containers).env).value;
      rules = builtins.toJSON egress;
    };
in
{
  lib-import-namespace-sets-the-address-and-the-policy =
    let
      seen = seenBy (clusterWith {
        namespace = "data";
      });
    in
    (
      seen.host == "db.data.svc.cluster.local"
      && lib.hasInfix "\"data\"" seen.rules
      && !(lib.hasInfix "\"platform\"" seen.rules)
    )
    || throw "the app sees ${builtins.toJSON seen}";

  lib-import-without-namespace-uses-its-own =
    let
      seen = seenBy (clusterWith { });
    in
    (seen.host == "db.platform.svc.cluster.local" && lib.hasInfix "\"platform\"" seen.rules)
    || throw "the app sees ${builtins.toJSON seen}";

  # An import the deploy does not wait for gives the app the same address and
  # policy.
  lib-import-wait-for-keeps-the-address-and-the-policy =
    let
      cluster = clusterWith { waitFor = "existence"; };
      marker = cluster.instances.platform.db.root.rawManifest;
    in
    (
      marker.metadata.annotations.${kixKeys.importWaitFor} == "existence"
      && seenBy cluster == seenBy (clusterWith { })
    )
    || throw "the app sees ${builtins.toJSON (seenBy cluster)}";

  # A Helm workload finds the Service through the import's marker.
  lib-import-namespace-of-the-marker-is-the-service-namespace =
    let
      marker =
        (clusterWith {
          namespace = "data";
        }).instances.platform.db.root;
      registry = builtins.attrValues (edges.mkServiceRefRegistry [ marker ]);
      index = builtins.attrNames (edges.mkServiceIndex [ marker ]);
    in
    (map (r: r.targetNamespace) registry == [ "data" ] && index == [ "data/db" ])
    || throw "the marker is registered as ${toString index}";
}
