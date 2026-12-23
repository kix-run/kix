# Tests for the harbor package's rendered environment, on a cluster with
# stand-ins for the database, valkey, and the blob claim.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  ...
}:

let
  harborPackage = import ../../../packages/stable/harbor;
  secretPackage = import ../../../packages/stable/secret;

  harborCluster =
    config:
    mkCluster [
      {
        instances.registry = {
          harbor = {
            package = harborPackage;
            config = {
              externalURL = "https://harbor.example.com";
            }
            // config;
          };
          harbor-secrets = {
            package = secretPackage;
            aliases = [ "harborSecrets" ];
            config.stringData = lib.genAttrs [
              "adminPassword"
              "secretKey"
              "coreSecret"
              "jobserviceSecret"
              "csrfKey"
              "registryHttpSecret"
              "registryPassword"
              "tokenPrivateKey"
            ] (_: "test");
          };
          harbor-db.package =
            { ... }:
            {
              meta = {
                version = "test";
                description = "database stub";
                owner = "test";
                defaultAliases = [ "database" ];
              };
              build =
                { self, scope, ... }:
                {
                  credentials = scope.mkSecret {
                    name = "harbor-db-credentials";
                    keys = [
                      "username"
                      "password"
                    ];
                    stringData = {
                      username = "harbor";
                      password = "pw";
                    };
                  };
                  root = {
                    resource = self.credentials;
                    out = {
                      host = "db.registry.svc";
                      port = "5432";
                      database = "registry";
                      username = "harbor";
                      tls = false;
                      credentials = self.credentials;
                    };
                  };
                };
            };
          valkey = {
            package = eval.mkImport {
              out = {
                host = "valkey.example.net";
                port = "6379";
              };
            };
            aliases = [ "redis" ];
          };
          blobs = {
            package = eval.mkImport {
              out.name = kixlib.untrackedRef {
                name = "blobs";
                kind = "PersistentVolumeClaim";
              };
            };
            aliases = [ "storage" ];
          };
        };
      }
    ];

  jobserviceEnv =
    config:
    let
      d = byName "harbor-jobservice" (ofKind "Deployment" (manifests (harborCluster config)));
      env = (builtins.head d.spec.template.spec.containers).env;
    in
    builtins.listToAttrs (map (e: lib.nameValuePair e.name (e.value or null)) env);
in
{
  # Webhook and Slack notifications reach public addresses only, and
  # jobservice.env can widen that.
  harbor-webhook-egress-public-only =
    let
      default = jobserviceEnv { };
      widened = jobserviceEnv {
        jobservice.env = {
          HARBOR_WEBHOOK_EGRESS_POLICY = "block_restricted";
          HARBOR_WEBHOOK_EGRESS_ALLOWLIST = "hooks.internal.example";
        };
      };
    in
    (
      default.HARBOR_WEBHOOK_EGRESS_POLICY == "public_only"
      && !(default ? HARBOR_WEBHOOK_EGRESS_ALLOWLIST)
      && widened.HARBOR_WEBHOOK_EGRESS_POLICY == "block_restricted"
      && widened.HARBOR_WEBHOOK_EGRESS_ALLOWLIST == "hooks.internal.example"
    )
    || throw "harbor webhook egress: ${builtins.toJSON { inherit default widened; }}";
}
