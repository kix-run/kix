# Tests for network policies between two instances of a namespace that has a
# ResourceQuota or a LimitRange. The namespace's name then carries the store
# paths of those objects, and the Service index uses it as an attribute name.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  mkCluster,
  netpolOn,
  manifests,
  ofKind,
  ...
}:

let
  resources = {
    requests.memory = "64Mi";
    limits.memory = "64Mi";
  };

  cache = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        service = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "cache";
          spec = {
            selector.app = "cache";
            ports = [
              {
                name = "tcp";
                port = 6379;
              }
            ];
          };
        };
        deployment = scope.mkDeployment {
          name = "cache";
          spec = {
            selector.matchLabels.app = "cache";
            template = {
              metadata.labels.app = "cache";
              spec.containers = [
                {
                  name = "cache";
                  image = "registry.example.com/cache:1";
                  inherit resources;
                }
              ];
            };
          };
        };
        root = self.service;
      };
  };

  web = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        cache,
        ...
      }:
      {
        deployment = scope.mkDeployment {
          name = "web";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec.containers = [
                {
                  name = "web";
                  image = "registry.example.com/web:1";
                  inherit resources;
                  env = [
                    {
                      name = "CACHE_HOST";
                      value = cache.out.fqdn;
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

  egressWith =
    settings:
    let
      cluster = mkCluster [
        netpolOn
        (
          { ref, ... }:
          {
            namespaces.shop = settings;
            instances.shop = {
              cache.package = cache;
              web = {
                package = web;
                deps.cache = ref.shop.cache;
              };
            };
          }
        )
      ];
    in
    builtins.toJSON (
      builtins.filter (m: lib.hasInfix "web-egress" m.metadata.name) (
        ofKind "CiliumNetworkPolicy" (manifests cluster)
      )
    );

  allowsCache = egress: lib.hasInfix "\"port\":6379" egress || throw "the policy is ${egress}";
in
{
  lib-service-index-in-a-namespace-with-a-quota = allowsCache (egressWith {
    resourceQuota."limits.memory" = "1Gi";
  });

  lib-service-index-in-a-namespace-with-a-limit-range = allowsCache (egressWith {
    limitRange = [
      {
        type = "Container";
        default.memory = "64Mi";
      }
    ];
  });

  lib-service-index-in-a-plain-namespace = allowsCache (egressWith { });
}
