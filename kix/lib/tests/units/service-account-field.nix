# Tests that the typed workload builders refuse a `serviceAccount` that is not
# a ServiceAccount resource (`checkServiceAccountField` in
# `scope/builders.nix`). Kubernetes reads a string there as the name, and Kix
# reads a resource, so a string stops the build with a fix.

{
  lib,
  k8s,
  mkCluster,
  evalFails,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };

  # The builders loaded so that `fail` returns `{ thrown = <sentences>; }`.
  # Only `fail` is read by the check, so the other arguments stay null.
  builders =
    let
      mod = helpers.loadCaught ../../scope/builders.nix { inherit lib k8s; };
    in
    mod.mkBuilders (
      lib.mapAttrs (_: _: null) (builtins.functionArgs mod.mkBuilders)
      // {
        fail = (helpers.caughtSentences ../../core/error.nix { inherit lib; }).failFor {
          instance = "apps/shop";
        };
      }
    );

  deploymentWith = serviceAccount: {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        web = scope.mkDeployment {
          name = "web";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template.spec = {
              inherit serviceAccount;
              containers = [
                {
                  name = "main";
                  image = "example/web:1";
                  resources = {
                    requests = {
                      cpu = "10m";
                      memory = "16Mi";
                    };
                    limits.memory = "64Mi";
                  };
                }
              ];
            };
          };
        };
        root = self.web;
      };
  };
in
{
  # A string `serviceAccount` stops the build with a Kix error, not a Nix
  # type error, which `tryEval` would not catch.
  service-account-field-string-fails = evalFails (mkCluster [
    { instances.apps.shop.package = deploymentWith "web"; }
  ]);

  # The refusal names the field and the value, and gives both fixes.
  service-account-field-string-message =
    let
      text =
        (builders.checkServiceAccountField "Deployment `web`" { serviceAccount = "web"; }).thrown or "";
    in
    (
      lib.hasInfix "Deployment `web` sets `serviceAccount` to the string \"web\"" text
      && lib.hasInfix "as `serviceAccount`" text
      && lib.hasInfix "as `serviceAccountName`" text
    )
    || throw "unexpected refusal: ${text}";

  # A pod spec without `serviceAccount`, or with null, passes unchanged.
  service-account-field-absent-passes =
    builders.checkServiceAccountField "Deployment `web`" { serviceAccount = null; } == {
      serviceAccount = null;
    }
    || throw "a null serviceAccount should pass";
}
