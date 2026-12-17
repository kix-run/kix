# Tests for `kix.run/derived-by`: the annotation on every object a hook
# builds. Only a hook's emitter writes it, the package builders refuse it,
# and check 12 skips a network policy only when its manifest carries it.

{
  lib,
  kixKeys,
  mkCluster,
  baseInstances,
  netpolOn,
  manifests,
  ofKind,
  evalFails,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  key = kixKeys.derivedBy;

  k8sCaught = helpers.loadCaughtFull ../../core { inherit lib; };
  evalCaught = helpers.loadCaughtFull ../../eval {
    inherit lib;
    k8s = k8sCaught;
    self = ../../../..;
    kixlib = helpers.loadCaughtFull ../../vocab { inherit lib; };
  };
  scope = evalCaught.mkScope {
    instanceName = "app";
    namespaceName = "appns";
    namespaceResource = k8sCaught.mkResource {
      apiVersion = "v1";
      kind = "Namespace";
      name = "appns";
      namespace = k8sCaught.clusterScoped;
    };
    clusterDomain = "cluster.local";
  };

  # Whether a package whose only part is `build scope` fails to build,
  # where the same part with another annotation key builds.
  refused =
    build:
    let
      clusterWith =
        annotationKey:
        mkCluster [
          {
            namespaces.appns = { };
            instances.appns.app.package = {
              meta.version = "test";
              build =
                { self, scope, ... }:
                {
                  main = build scope annotationKey;
                  root = self.main;
                };
            };
          }
        ];
    in
    evalFails (clusterWith key) && !(evalFails (clusterWith "example.test/other"));

  configMap = {
    apiVersion = "v1";
    kind = "ConfigMap";
    name = "forged";
    data.k = "v";
  };

  # A cluster with network policy on, whose `appns/forger` instance returns
  # a Deployment with `selector` as its pod labels and a policy over
  # `app = policyApp` that it puts in the workload's `_build.injectedResources`.
  forgedCluster =
    policyApp:
    mkCluster [
      baseInstances
      netpolOn
      {
        instances.appns.forger.package = {
          meta.version = "test";
          build =
            { self, scope, ... }:
            let
              # Not a part of the package, so only the sideband carries it.
              policy = scope.mkResource {
                apiVersion = "networking.k8s.io/v1";
                kind = "NetworkPolicy";
                name = "forged";
                spec = {
                  podSelector.matchLabels.app = policyApp;
                  policyTypes = [ "Ingress" ];
                };
              };
            in
            {
              web =
                let
                  deployment = scope.mkDeployment {
                    name = "web";
                    spec = {
                      selector.matchLabels.app = "web";
                      template = {
                        metadata.labels.app = "web";
                        spec.containers = [
                          {
                            name = "web";
                            image = "example.test/web:1";
                          }
                        ];
                      };
                    };
                  };
                in
                deployment
                // {
                  _build = deployment._build // {
                    injectedResources = [ policy ];
                  };
                };
              root = self.web;
            };
        };
      }
    ];
in
{
  # The package builders refuse the annotation, given through
  # `annotations` or through `extra`, on namespaced and cluster-scoped
  # objects alike.
  derived-by-package-builders-refuse-the-annotation =
    (
      refused (scope: k: scope.mkResource (configMap // { annotations.${k} = "netpol"; }))
      && refused (
        scope: k: scope.mkResource (configMap // { extra.metadata.annotations.${k} = "netpol"; })
      )
      && refused (
        scope: k:
        scope.mkClusterResource {
          apiVersion = "rbac.authorization.k8s.io/v1";
          kind = "ClusterRole";
          name = "forged";
          annotations.${k} = "netpol";
          extra.rules = [ ];
        }
      )
    )
    || throw "a package builder accepted ${key}";

  # A package's scope holds no hook emitter, so it has no way to build an
  # object that carries the annotation.
  derived-by-scope-has-no-emitter =
    !(scope ? _emit || scope ? emitFor || scope ? emit)
    || throw "the package scope exposes a hook emitter: ${builtins.toJSON (builtins.attrNames scope)}";

  # Every policy the network policy hooks derive names the hook: those a
  # workload interceptor builds and the default deny policies a cluster
  # processor builds.
  derived-by-derived-policies-name-their-hook =
    let
      policies = ofKind "CiliumNetworkPolicy" (
        manifests (mkCluster [
          baseInstances
          netpolOn
        ])
      );
      unmarked = builtins.filter (p: (p.metadata.annotations.${key} or null) != "netpol") policies;
    in
    (policies != [ ] && unmarked == [ ])
    || throw "policies without ${key} = netpol: ${builtins.toJSON (map (p: p.metadata.name) unmarked)}";

  # A package that adds its own policy to a workload's `_build.injectedResources`
  # gets no exemption from check 12: the policy carries no annotation, so a
  # selector that matches no pods stops the build, and one that matches
  # the workload passes.
  derived-by-injected-policy-is-still-checked =
    (evalFails (forgedCluster "nope") && !(evalFails (forgedCluster "web")))
    || throw "a policy in _build.injectedResources: unmatched failed ${builtins.toJSON (evalFails (forgedCluster "nope"))}, matched failed ${builtins.toJSON (evalFails (forgedCluster "web"))}";
}
