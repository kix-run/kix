# Tests for the vaultwarden package's checks of its own options. Mail and an
# outside PostgreSQL are tested in smtp.nix.

{
  lib,
  kixlib,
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

  # Return the failed assertions of a cluster with one Vaultwarden, whose
  # `env` is `env`.
  failedOf =
    env:
    (evalCaught.buildCluster {
      name = "test";
      modules = [
        (
          { ref, ... }:
          {
            instances.vault = {
              vaultwarden = {
                package = import ../../../packages/experimental/vaultwarden;
                config = {
                  domain = "https://vault.example.org";
                  inherit env;
                };
              };
              storage = {
                package = import ../../../packages/stable/persistent-volume-claim;
                config = {
                  size = "1Gi";
                  storageClassName = "standard";
                };
              };
              standard-class = storageClassImport "standard";
              database-login = {
                package = import ../../../packages/stable/secret;
                config.stringData = {
                  username = "vault";
                  password = "pw";
                };
              };
              database.package = evalCaught.mkImport {
                scope = "namespace";
                out = {
                  host = "postgres.example.org";
                  port = "5432";
                  database = "vault";
                  tls = true;
                  credentials = ref.vault.database-login;
                };
              };
            };
          }
        )
      ];
    }).diagnostics.failedAssertions;

  signups = value: failedOf { SIGNUPS_ALLOWED = value; };
  refusal = map (a: [
    (a.id or null)
    (a.option or null)
  ]);
in
{
  # Vaultwarden 1.38.0 ignores a boolean it cannot read and falls back to its
  # own default, which allows sign-ups. `$$(OPEN)` is the literal text
  # `$(OPEN)`.
  vaultwarden-refuses-unreadable-signups =
    let
      found = lib.genAttrs [
        "off"
        "on"
        ""
        " false"
        "disabled"
        "$$(OPEN)"
      ] (value: refusal (signups value));
    in
    builtins.all (
      r:
      r == [
        [
          "K8335"
          "env.SIGNUPS_ALLOWED"
        ]
      ]
    ) (builtins.attrValues found)
    || throw "unreadable SIGNUPS_ALLOWED: ${builtins.toJSON found}";

  # The spellings Vaultwarden reads pass, and so does a value the build
  # cannot see: one from a Secret, a field, or another variable.
  vaultwarden-accepts-readable-signups =
    let
      values = [
        "true"
        "t"
        "yes"
        "y"
        "1"
        "false"
        "f"
        "no"
        "n"
        "0"
        "FALSE"
        "No"
        null
        "$(OPEN)"
        {
          valueFrom.secretKeyRef = {
            name = kixlib.untrackedRef "vaultwarden-settings";
            key = "signups";
          };
        }
        { valueFrom.fieldRef.fieldPath = "metadata.labels['signups']"; }
      ];
      failed = builtins.filter (value: signups value != [ ]) values;
      unset = failedOf { };
    in
    (failed == [ ] && unset == [ ])
    || throw "readable SIGNUPS_ALLOWED refused: ${builtins.toJSON failed}, unset: ${builtins.toJSON unset}";
}
