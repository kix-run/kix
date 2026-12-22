# Tests for the grafana package's checks of its own options. Single sign-on,
# mail, and the Loki datasource are tested in oidc.nix, smtp.nix, and
# loki-contract.nix.

{
  lib,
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
  failedOf =
    config:
    (evalCaught.buildCluster {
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
          };
        }
      ];
    }).diagnostics.failedAssertions;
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
}
