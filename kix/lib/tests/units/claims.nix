# Tests for `scope.claim` (scope/builders.nix, eval/checks/claims.nix). The
# units of the packages that use it check what each one claims.
{ lib, mkClusterCaught, ... }:

let
  # A package that claims the user `config.user`, with a value when
  # `config.value` is set.
  package =
    { scope, lib, ... }:
    {
      meta.version = "test";
      options = {
        user = lib.mkOption { type = lib.types.str; };
        value = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
        };
      };
      build =
        { self, config, ... }:
        {
          userClaim = scope.claim {
            what = "the user \"${config.user}\" on data/db";
            inherit (config) value;
            fix = "Set `user` to a different name.";
          };
          main = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = scope.instanceName;
          };
          root = self.main;
        };
    };
  # Return the errors of a cluster with one instance per element of `configs`.
  failures =
    configs:
    (mkClusterCaught [
      {
        instances = lib.listToAttrs (
          lib.imap1 (i: config: {
            name = "ns${toString i}";
            value.app = { inherit package config; };
          }) configs
        );
      }
    ]).diagnostics.failedAssertions;
  app = {
    user = "app";
  };
  shared = app // {
    value = "same";
  };
in
{
  claims-refuse-a-second-owner =
    let
      failed = failures [
        app
        app
        { user = "other"; }
      ];
      error = builtins.head failed;
    in
    (
      builtins.length failed == 1
      && error.id == "K8890"
      && lib.hasInfix "2 instances manage the user \"app\" on data/db: ns1/app, ns2/app," error.message
      && error.fix == "Set `user` to a different name."
    )
    || throw "two owners of one user: ${builtins.toJSON failed}";

  # Instances share a claim only when all of them give the same value.
  claims-share-with-the-same-value =
    let
      count = configs: builtins.length (failures configs);
    in
    (
      count [
        shared
        shared
      ] == 0
      &&
        count [
          shared
          shared
          app
        ] == 1
      &&
        count [
          shared
          (app // { value = "different"; })
        ] == 1
    )
    || throw "a shared claim was refused, or a claim with another value was accepted";
}
