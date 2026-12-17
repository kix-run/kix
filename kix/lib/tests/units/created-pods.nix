# Tests for the labels of `scope.createdPods`: pods Kix does not render, such
# as pods people start with kubectl, which a Service or network policy in the
# instance's namespace selects. The selector checks in eval/validate.nix match
# them as they match a rendered pod template.

{
  lib,
  mkCluster,
  baseInstances,
  evalFails,
  manifests,
  ...
}:

let
  # A package whose network policy and Service select pods with the label
  # `app = "runner"`. With `declare`, it declares those pods with
  # `scope.createdPods`. `labels` overrides the declared labels.
  runnerPackage =
    {
      declare ? true,
      labels ? {
        app = "runner";
      },
    }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        let
          selected = if declare then self.runners.out.labels else { app = "runner"; };
        in
        {
          policy = scope.mkResource {
            apiVersion = "networking.k8s.io/v1";
            kind = "NetworkPolicy";
            name = "runner";
            extra.spec = {
              podSelector.matchLabels = selected;
              policyTypes = [ "Egress" ];
              egress = [ { } ];
            };
          };
          service = scope.mkResource {
            apiVersion = "v1";
            kind = "Service";
            name = "runner";
            extra.spec = {
              selector = selected;
              ports = [
                {
                  port = 80;
                  targetPort = 8080;
                }
              ];
            };
          };
          root = self.policy;
        }
        // lib.optionalAttrs declare {
          runners = scope.createdPods { inherit labels; };
        };
    };

  clusterWith =
    instances:
    mkCluster [
      baseInstances
      { inherit instances; }
    ];
in
{
  created-pods-selectors-match-declared-labels =
    let
      ms = manifests (clusterWith {
        jobs.runner.package = runnerPackage { };
      });
      policy = lib.findFirst (m: m.kind == "NetworkPolicy") null ms;
    in
    (policy != null && policy.spec.podSelector.matchLabels == { app = "runner"; })
    || throw "a network policy over declared pods did not build";

  created-pods-undeclared-pods-refused =
    let
      result = builtins.tryEval (
        builtins.deepSeq (manifests (clusterWith {
          jobs.runner.package = runnerPackage { declare = false; };
        })) true
      );
    in
    !result.success || throw "a network policy over pods nothing declares was accepted";

  # Labels that do not include the selector's do not match it.
  created-pods-labels-must-cover-the-selector =
    evalFails (clusterWith {
      jobs.runner.package = {
        meta.version = "test";
        build =
          { self, scope, ... }:
          {
            policy = scope.mkResource {
              apiVersion = "networking.k8s.io/v1";
              kind = "NetworkPolicy";
              name = "runner";
              extra.spec = {
                podSelector.matchLabels = {
                  app = "runner";
                  tier = "batch";
                };
                policyTypes = [ "Egress" ];
                egress = [ { } ];
              };
            };
            runners = scope.createdPods { labels.app = "runner"; };
            root = self.policy;
          };
      };
    })
    || throw "a selector wider than the declared labels was accepted";

  # A declaration through `scope.forNamespace` stands for pods in that
  # namespace, and may not set `needs`, whose approval labels only the
  # instance's own namespace.
  created-pods-for-namespace =
    let
      withDeclaration =
        f:
        clusterWith {
          jobs.runner.package = runnerPackage { declare = false; };
          other.declarer.package = {
            meta.version = "test";
            build =
              { self, scope, ... }:
              {
                runners = f (scope.forNamespace "jobs");
                cm = scope.mkResource {
                  apiVersion = "v1";
                  kind = "ConfigMap";
                  name = "declarer";
                };
                root = self.cm;
              };
          };
        };
    in
    (
      !(evalFails (withDeclaration (s: s.createdPods { labels.app = "runner"; })))
      && evalFails (
        withDeclaration (
          s:
          s.createdPods {
            labels.app = "runner";
            needs.runAsRoot = "runs as root";
          }
        )
      )
    )
    || throw "a declaration through scope.forNamespace was placed wrongly";

  # Declared pods run in the declaring instance's namespace, so they do not
  # satisfy a selector in another namespace.
  created-pods-stay-in-their-namespace =
    evalFails (clusterWith {
      jobs.runner.package = runnerPackage { declare = false; };
      other.declarer.package = {
        meta.version = "test";
        build =
          { self, scope, ... }:
          {
            runners = scope.createdPods { labels.app = "runner"; };
            cm = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "declarer";
            };
            root = self.cm;
          };
      };
    })
    || throw "pods declared in another namespace satisfied a selector";
}
