# vaultwarden: Vaultwarden, a Bitwarden-compatible password manager
# server, on PostgreSQL.
#
# `out`: `version`, the Vaultwarden version `image.tag` names.
#
# Installs a Deployment and a Service on port 8080, and a route through
# `kix.expose` when the cluster has an ingress controller or a gateway.
# Vaultwarden's `DOMAIN` is the route's URL unless `domain` is set.
#
# Dependencies:
#   storage (required)    a claim, mounted at /data, for attachments, icons,
#                         and keys
#   database (required)   a PostgreSQL database and role honouring the
#                         Postgres database contract
#                         (kix.contracts.postgresDatabase), such as
#                         stackgres-database
#   smtp (optional)       a mail server honouring the SMTP contract
#                         (kix.contracts.smtp), usually a kix.mkImport, for
#                         invitations, verification, and alerts
#
# Minimal instance, with a stackgres-cluster `postgres` elsewhere:
#
#   instances.vault = {
#     storage = {
#       package = packages.persistent-volume-claim;
#       config.size = "1Gi";
#     };
#     vaultwarden-db.package = packages.experimental.stackgres-database;
#     vaultwarden-db-password = {
#       package = packages.secret;
#       aliases = [ "password" ];
#       config = { source = ./secrets/vaultwarden-db.yaml; keys = [ "password" ]; };
#     };
#     vaultwarden.package = packages.experimental.vaultwarden;   # takes deps.storage
#   };                                              # and deps.database
#
# Mail: with `smtp` wired, the package sets SMTP_HOST, SMTP_PORT,
# SMTP_SECURITY (`starttls`, `force_tls` for implicit TLS, or `off`),
# SMTP_FROM (the server's `out.from`, or `mail.from`), and the login from
# its `out.credentials`, and refuses them in `env`. Vaultwarden refuses to
# send when the server does not offer STARTTLS. A server outside the cluster gets
# egress to any address on its port, because the network policy cannot name
# a host outside the cluster.
#
# `out`: the Service's `name`, `fqdn`, and `port` (8080).
#
# Escape hatches: `env` for Vaultwarden settings (signups, invitations,
# ADMIN_TOKEN), `ingress` for the route, and the instance's `partsOverlays`.
#
# Upgrades: Vaultwarden runs its pending database migrations when it starts.
# 1.38.0 takes over the database and the data folder that 1.37.5 left behind.
# The image's user, port, health path, and start script are unchanged.
# Upstream says nothing about which versions upgrade directly to which. Its
# 1.38.0 migrations drop the `sends.organization_uuid` column that 1.37.5
# reads, so 1.37.5 on a migrated database becomes ready but fails every vault
# sync. Going back means restoring a backup of the database and the data
# volume taken before the upgrade, then deploying the older package with
# `kix deploy --accept-migrations`. Since 1.38.0, ENFORCE_SINGLE_ORG_WITH_RESET_PW_POLICY defaults to true. Since
# 1.37.0, Vaultwarden trusts the client IP header (IP_HEADER, which the
# package sets to X-Forwarded-For) only from private addresses, and takes the
# last address in it that is not private. When a proxy or a CDN with a public
# address is in front, set IP_HEADER_TRUSTED_PROXIES in `env` to its ranges
# and the cluster's private ones. Vaultwarden logs an
# error and uses its own default when a value in `env` has the wrong type. The
# build refuses such a value for SIGNUPS_ALLOWED only, where Vaultwarden's
# default is less safe than the package's. A value that fails validation, such
# as LOGIN_RATELIMIT_SECONDS = "0", stops startup.
#
# Limits: one replica with the Recreate strategy. The database password goes
# into DATABASE_URL unescaped, so it must not contain URL delimiters such as
# `@`, `/`, or `:`.

{
  scope,
  lib,
  kix,
}:

let
  release = "1.38.0";
  name = scope.instanceName;

  # The spellings that Vaultwarden reads as a boolean, in any letter case and
  # with no spaces around them (`get_env_bool` in src/util.rs at 1.38.0).
  # Check them again when `release` moves.
  booleans = [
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
  ];

  # Return true when Vaultwarden can read the `env` value as a boolean, or
  # when the build cannot tell. A `valueFrom` source and a `$(NAME)`
  # reference get their value in the cluster. `$$` is Kubernetes' escape for
  # a literal `$`, so `$$(NAME)` is no reference.
  maybeBoolean =
    value:
    !builtins.isString value
    || lib.hasInfix "$(" (builtins.replaceStrings [ "$$" ] [ "" ] value)
    || builtins.elem (lib.toLower value) booleans;

  # init-chown-data runs as root. When security.nonRoot would fail the
  # build, fail it here instead with the override that lets the migration
  # deploy through.
  chownOverrideHint = "initChownData adds the root init container 'init-chown-data', which triggers the security.nonRoot scorecard rule. When security.nonRoot is at error level, allow this migration deploy in scorecard.exceptions in the cluster definition: { rule = \"security.nonRoot\"; instance = \"${scope.namespaceName}/${scope.instanceName}\"; container = \"init-chown-data\"; level = \"warning\"; reason = \"One deploy to chown the data volume.\"; } (or set accept = true instead of level). Once the pod starts, set initChownData = false and remove the exception.";
  nonRootFailsBuild =
    clusterConfig:
    kix.scorecard.effectiveSeverity {
      inherit clusterConfig;
      rule = "security.nonRoot";
      namespaceName = scope.namespaceName;
      instanceName = scope.instanceName;
      container = "init-chown-data";
      owner = "app-team";
    } == "error";
in
{
  meta = {
    name = "vaultwarden";
    warnings.initChownDataEnabled.description = "`initChownData` adds an init container that runs as root";
    version = release;
    description = "Vaultwarden: Bitwarden-compatible password manager";
    owner = "app-team";
  };

  deps.database.assertions = kix.contracts.postgresDatabase.assertions;

  # Vaultwarden ignores a boolean it cannot read and uses its own default.
  # For SIGNUPS_ALLOWED that is true, while the package sets false.
  assertions =
    { config, ... }:
    let
      value = config.env.SIGNUPS_ALLOWED or null;
    in
    [
      {
        assertion = maybeBoolean value;
        id = "K8335";
        option = "env.SIGNUPS_ALLOWED";
        message = "`env.SIGNUPS_ALLOWED` is ${builtins.toJSON value}, which Vaultwarden cannot read as true or false. Vaultwarden ignores such a value, and its own default for this setting is `true` (sign-ups allowed).";
        fix = "Set `env.SIGNUPS_ALLOWED` to `\"false\"` or `\"true\"`, or remove it to use the package's default, `\"false\"`.";
      }
    ];

  # Printed on the build that passes too, as the reminder to undo the
  # override afterwards.
  warnings =
    { config, ... }:
    lib.optional config.initChownData {
      rule = "initChownDataEnabled";
      message = chownOverrideHint;
    };

  options = {
    image = kix.options.image {
      repository = "docker.io/vaultwarden/server";
      tag = "${release}-alpine";
      digest = "sha256:2a74f1a9c84a5c51a516e506628b0ceadc4b86d59612857a724f4a0f91aa9707";
      pullPolicy = null;
    };
    init.image = kix.options.image {
      repository = "docker.io/library/busybox";
      tag = "1.38.0";
      digest = "sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4";
      pullPolicy = null;
      description = "Image of the init-chown-data container, which runs while `initChownData` is true. It needs `chown`.";
    };
    domain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Public URL (e.g. https://vault.example.com), which invitation links and WebAuthn need. Default: the URL kix.expose routes (exposure.url); evaluation fails when Kix cannot derive one. Set it when TLS terminates outside Kix, for example behind cloudflared.";
    };
    env = kix.options.env // {
      description = "Extra Vaultwarden environment variables (Vaultwarden's `.env.template` lists them). A value is a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. The package sets SIGNUPS_ALLOWED = \"false\", INVITATIONS_ALLOWED = \"true\", and SHOW_PASSWORD_HINT = \"false\"; a value here replaces them and null removes them. The build refuses a SIGNUPS_ALLOWED that Vaultwarden cannot read as a boolean, such as \"off\", because Vaultwarden ignores it and its own default is true. It does not check a `valueFrom` source or a value with a `$(NAME)` reference. ADMIN_TOKEN turns on the admin panel; give it the token's Argon2 hash, from a Secret. The package owns the database, address, and data folder variables.";
    };
    # The guerzon/vaultwarden chart sets no resources; these are the values
    # its values.yaml suggests.
    resources = kix.options.resources {
      requests = {
        cpu = "50m";
        memory = "256Mi";
      };
      limits = {
        cpu = "300m";
        memory = "1Gi";
      };
    };
    ingress = kix.options.ingress;
    mail = kix.contracts.smtp.options;
    initChownData = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Run `chown -R 1001:1001 /data` as root in an init container before
        Vaultwarden starts. Vaultwarden runs as uid 1001, and fsGroup does
        not change ownership on hostPath or local-path volumes, so a volume
        written by an earlier root-run release stays unwritable. Enable
        this for the first deploy after such an upgrade. The init container
        fails the `security.nonRoot` scorecard rule, so that deploy also
        needs a `scorecard.exceptions` entry that lowers `security.nonRoot`
        to `warning` or sets `accept = true` for `init-chown-data` when
        that rule is enforced as an error (the build error prints the entry
        to copy). Set `initChownData = false` and remove the exception once
        the pod has started.
      '';
    };
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        storage,
        database,
        smtp ? null,
        scope,
        kix,
        ...
      }:
      let
        relay = kix.contracts.smtp.helpers.settings {
          inherit scope;
          inherit smtp;
          inherit (config.mail) from;
        };

        healthCheck = {
          httpGet = {
            path = "/alive";
            port = "http";
          };
          periodSeconds = 10;
          timeoutSeconds = 1;
        };

        # DB_USERNAME and DB_PASSWORD come from the database's credentials
        # Secret; Kubernetes substitutes $(VAR) from variables defined
        # earlier in the list. toString lets an integer port reach the
        # contract assertion, which names it, instead of failing here.
        databaseUrl = "postgresql://$(DB_USERNAME):$(DB_PASSWORD)@${database.out.host}:${toString database.out.port}/${database.out.database}";

        dataMount = kix.mount.pvc storage { mountPath = "/data"; };
      in
      {
        deployment =
          {
            name = name;
            dataVersion = kix.image.minorVersion config.image;
            spec = {
              replicas = 1;
              strategy.type = "Recreate";
              selector.matchLabels = scope.selectorLabels;
              # A changed database password restarts the pods, which read it
              # once at start. A Secret Kix does not build has no hash.
              template.metadata.annotations =
                lib.optionalAttrs (database.out.credentials.out ? contentHash) {
                  "checksum/database" = database.out.credentials.out.contentHash;
                }
                //
                  lib.optionalAttrs
                    (relay != null && relay.credentials != null && relay.credentials.out ? contentHash)
                    {
                      "checksum/smtp" = relay.credentials.out.contentHash;
                    };
              template.spec = {
                automountServiceAccountToken = false;
                # Kubernetes default: Rocket's own shutdown grace is a few
                # seconds.
                terminationGracePeriodSeconds = 30;
                # The image defines no user. uid 1001 and the fsGroup follow
                # the guerzon/vaultwarden chart's suggested security context;
                # fsGroup makes the data volume writable on provisioners that
                # honour it, and OnRootMismatch skips the recursive relabel
                # once the volume root already has that group.
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 1001;
                  runAsGroup = 1001;
                  fsGroup = 1001;
                  fsGroupChangePolicy = "OnRootMismatch";
                };
                ${if config.initChownData then "initContainers" else null} = lib.singleton (
                  if nonRootFailsBuild clusterConfig then
                    scope.fail {
                      option = "initChownData";
                      message = chownOverrideHint;
                    }
                  else
                    {
                      name = "init-chown-data";
                      image = kix.image.ref config.init.image;
                      command = [
                        "chown"
                        "-R"
                        "1001:1001"
                        dataMount.mountPath
                      ];
                      securityContext = {
                        runAsNonRoot = false;
                        runAsUser = 0;
                        allowPrivilegeEscalation = false;
                        readOnlyRootFilesystem = true;
                        capabilities = {
                          add = [ "CHOWN" ];
                          drop = [ "ALL" ];
                        };
                      };
                    }
                );
                containers = [
                  (
                    {
                      name = "vaultwarden";
                      image = kix.image.ref config.image;
                      ports = [ (kix.port "http" 8080) ];
                      env =
                        (database.out.credentials.out.mkEnv {
                          DB_USERNAME = "username";
                          DB_PASSWORD = "password";
                        })
                        ++ kix.mkEnvVars (
                          kix.mergeEnv {
                            inherit scope;
                            defaults = {
                              SIGNUPS_ALLOWED = "false";
                              INVITATIONS_ALLOWED = "true";
                              SHOW_PASSWORD_HINT = "false";
                              # Every controller sets this header. A Gateway's
                              # proxies send no X-Real-IP, which is
                              # Vaultwarden's own default.
                              IP_HEADER = "X-Forwarded-For";
                            };
                            owned = [
                              {
                                vars.DATABASE_URL = databaseUrl;
                                names = [
                                  "DB_USERNAME"
                                  "DB_PASSWORD"
                                ];
                                from = "the database dependency";
                                fix = "Wire another database through deps.database instead.";
                              }
                              {
                                vars.DOMAIN = if config.domain != null then config.domain else self.exposure.url;
                                from = "the `domain` option or the instance's route";
                                fix = "Set `domain` instead.";
                              }
                              {
                                vars.DATA_FOLDER = dataMount.mountPath;
                                from = "the storage dependency, which the package mounts at ${dataMount.mountPath}";
                                fix = "Remove it.";
                              }
                            ]
                            ++ lib.optional (relay != null) {
                              vars = {
                                SMTP_HOST = relay.host;
                                SMTP_PORT = relay.port;
                                SMTP_SECURITY =
                                  {
                                    starttls = "starttls";
                                    implicit = "force_tls";
                                    none = "off";
                                  }
                                  .${relay.tls};
                                SMTP_FROM = relay.from;
                              }
                              // lib.optionalAttrs (relay.credentials != null) {
                                SMTP_USERNAME = relay.credentials.out.keyRef "username";
                                SMTP_PASSWORD = relay.credentials.out.keyRef "password";
                              };
                              names = [
                                "SMTP_USERNAME"
                                "SMTP_PASSWORD"
                                "SMTP_USERNAME_FILE"
                                "SMTP_PASSWORD_FILE"
                                "USE_SENDMAIL"
                              ];
                              from = "the smtp dependency";
                              fix = "Wire another SMTP instance through deps.smtp, or set mail.from.";
                            }
                            ++ [
                              {
                                vars = {
                                  ROCKET_ADDRESS = "0.0.0.0";
                                  ROCKET_PORT = "8080";
                                };
                                from = "the package, whose probes and Service use port 8080";
                                fix = "Remove it.";
                              }
                            ];
                          } config.env
                        );
                      livenessProbe = healthCheck // {
                        initialDelaySeconds = 5;
                        failureThreshold = 10;
                      };
                      readinessProbe = healthCheck // {
                        initialDelaySeconds = 5;
                        failureThreshold = 3;
                      };
                      resources = config.resources;
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        readOnlyRootFilesystem = true;
                      };
                    }
                    // lib.optionalAttrs (config.image.pullPolicy != null) {
                      imagePullPolicy = config.image.pullPolicy;
                    }
                  )
                ];
              };
            };
          }
          |> kix.withMountsOn ([ "vaultwarden" ] ++ lib.optional config.initChownData "init-chown-data") [
            dataMount
          ]
          |> scope.mkDeployment;

        mailEgress = kix.contracts.smtp.helpers.egressPolicy {
          inherit scope;
          smtp = relay;
          name = "${name}-mail-egress";
          selector = self.deployment.out.selector;
        };

        service = self.deployment |> kix.service.fromWorkload { inherit name; } |> scope.mkResource;

        root = {
          resource = self.service;
          out.version = kix.image.version config.image;
        };
      }
    )
    (kix.expose {
      service = "service";
      # An attachment can take longer than Envoy's default of 15 seconds.
      timeouts.request = "0s";
    })
  ];
}
