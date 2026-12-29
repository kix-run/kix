# Tests for the grafana package's checks of its own options. Single sign-on,
# mail, and the Loki datasource are tested in oidc.nix, smtp.nix, and
# loki-contract.nix.

{
  lib,
  eval,
  evalFails,
  manifests,
  storageClassImport,
  ...
}:

let
  # The evaluator loaded so that a failed assertion does not stop the
  # build, which leaves `diagnostics.failedAssertions` readable.
  helpers = import ../caught.nix { inherit lib; };
  evalCaught = helpers.loadCaught ../../eval {
    inherit lib;
    k8s = import ../../core { inherit lib; };
    self = ../../../..;
    kixlib = helpers.loadCaught ../../vocab { inherit lib; };
  };
  # Return a cluster with one Grafana, and the instances of `beside` next to
  # it.
  clusterWith = clusterFrom evalCaught;
  clusterFrom =
    evaluator: beside: config:
    evaluator.buildCluster {
      name = "test";
      modules = [
        {
          instances.monitoring = {
            grafana = {
              package = import ../../../packages/stable/grafana;
              inherit config;
            };
            grafana-admin = {
              package = import ../../../packages/stable/secret;
              aliases = [ "grafanaAdmin" ];
              config.stringData = {
                admin-user = "admin";
                admin-password = "pw";
              };
            };
          }
          // beside;
        }
      ];
    };
  failedOf = config: (clusterWith { } config).diagnostics.failedAssertions;
in
{
  # Grafana 13.4.1 ignores the frontend sandbox list, so a non-empty one is
  # refused in `settings` and in both `env` forms, and an empty or null one
  # is not.
  grafana-refuses-frontend-sandbox =
    let
      setting = value: failedOf { settings.security.enable_frontend_sandbox_for_plugins = value; };
      variable = value: failedOf { env.GF_SECURITY_ENABLE_FRONTEND_SANDBOX_FOR_PLUGINS = value; };
      file = failedOf {
        env.GF_SECURITY_ENABLE_FRONTEND_SANDBOX_FOR_PLUGINS__FILE = "/etc/sandbox-plugins";
      };
      optionsOf = map (a: [
        (a.id or null)
        (a.option or null)
      ]);
      found = {
        setting = optionsOf (setting "some-panel,other-app");
        variable = optionsOf (variable "some-panel");
        file = optionsOf file;
      };
    in
    (
      found == {
        setting = [
          [
            "K2007"
            "settings.security.enable_frontend_sandbox_for_plugins"
          ]
        ];
        variable = [
          [
            "K2007"
            "env.GF_SECURITY_ENABLE_FRONTEND_SANDBOX_FOR_PLUGINS"
          ]
        ];
        file = [
          [
            "K2007"
            "env.GF_SECURITY_ENABLE_FRONTEND_SANDBOX_FOR_PLUGINS__FILE"
          ]
        ];
      }
      && failedOf { } == [ ]
      && setting "" == [ ]
      && setting null == [ ]
      && variable null == [ ]
    )
    || throw "frontend sandbox: ${builtins.toJSON found}";

  # `grafanaSecretKey` sets the key of both of Grafana's stores, restarts the
  # pod when it changes, and refuses the same settings elsewhere. An instance
  # with `storage` and no key warns.
  grafana-secret-key =
    let
      storage = {
        storage = {
          package = import ../../../packages/stable/persistent-volume-claim;
          config = {
            size = "1Gi";
            storageClassName = "standard";
          };
        };
        standard-class = storageClassImport "standard";
      };
      key = value: {
        grafana-secret-key = {
          package = import ../../../packages/stable/secret;
          aliases = [ "grafanaSecretKey" ];
          config.stringData.key = value;
        };
      };
      podOf =
        cluster:
        (lib.findFirst (m: m.kind == "Deployment" && m.metadata.name == "grafana") null (manifests cluster))
        .spec.template;
      settingsOf =
        cluster:
        builtins.listToAttrs (
          map (e: lib.nameValuePair e.name (e.value or e.valueFrom.secretKeyRef))
            (lib.findFirst (c: c.name == "grafana") null (podOf cluster).spec.containers).env
        );
      warnsOf =
        beside: config:
        builtins.any (w: w.rule == "package.grafana.defaultSecretKey")
          (clusterWith beside config).instances.monitoring.grafana._diagnostics.warnings;
      refused = config: evalFails (clusterFrom eval (key "a") config);
      with' = settingsOf (clusterWith (key "a") { });
      hashOf =
        value: (podOf (clusterWith (key value) { })).metadata.annotations."checksum/grafana-secret-key";
    in
    (
      with'.GF_SECURITY_SECRET_KEY == {
        name = "grafana-secret-key";
        key = "key";
      }
      && with'.GF_SECRETS_MANAGER_ENCRYPTION_SECRET_KEY_V1_SECRET_KEY == with'.GF_SECURITY_SECRET_KEY
      && !(settingsOf (clusterWith { } { }) ? GF_SECURITY_SECRET_KEY)
      && hashOf "a" != hashOf "b"
      && refused { env.GF_SECURITY_SECRET_KEY = "b"; }
      && refused { settings.security.secret_key = "b"; }
      && warnsOf storage { }
      && !warnsOf storage { settings.security.secret_key = "b"; }
      && !warnsOf (storage // key "a") { }
      && !warnsOf { } { }
    )
    || throw "grafanaSecretKey: ${builtins.toJSON with'}";
}
