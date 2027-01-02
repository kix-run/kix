# rocketchat: Rocket.Chat, a team chat server, with its data in MongoDB.
#
# Installs a Deployment and a Service on port 3000, and a route through
# `kix.expose` when the cluster has an ingress controller or a gateway and the
# instance has a host (`ingress.host`, or the cluster's `cluster.domain`).
# Rocket.Chat needs to know its own address, so without a route the build
# fails unless `env.ROOT_URL` gives one. Messages, users, settings, and,
# without an `s3Bucket`, uploaded files are in MongoDB, so the pod is
# stateless.
#
# Dependencies:
#   mongodbDatabase (required)    a database and a user on a MongoDB replica
#                                 set, honouring the MongoDB database contract
#                                 (kix.contracts.experimental.mongodbDatabase),
#                                 such as percona-mongodb-database. MongoDB 8.0
#                                 is the version Rocket.Chat 9.1 supports.
#   adminCredentials (required)   a secret with the keys `username` and
#                                 `password` for the first administrator.
#   s3Bucket (optional)           an S3 bucket for uploaded files
#                                 (kix.contracts.s3Bucket), such
#                                 as garage-bucket. Without it, files are
#                                 stored in MongoDB (GridFS).
#   smtp (optional)               a mail server (kix.contracts.smtp).
#   prometheus (optional)         a ServiceMonitor and an alert. The container
#                                 serves metrics on port 9458 while
#                                 `metrics.enabled` is true, with or without
#                                 this dependency, so adding a Prometheus does
#                                 not restart Rocket.Chat.
#
# Minimal instances, with a percona-mongodb-cluster `mongodb` in the namespace
# `data` (clusters/test-rocketchat.nix has the same ones):
#
#   instances.chat = {
#     rocketchat = {
#       package = packages.experimental.rocketchat;
#       config.ingress.host = "chat.example.org";
#     };
#     rocketchat-db = {
#       package = packages.experimental.percona-mongodb-database;
#       deps.mongodb = ref.data.mongodb;
#       deps.password = ref.chat.rocketchat-db-password;
#     };
#     rocketchat-db-password = {
#       package = packages.secret;
#       config = { source = ./secrets/rocketchat-db.sops.yaml; keys = [ "password" ]; };
#     };
#     rocketchat-admin = {
#       package = packages.secret;
#       aliases = [ "adminCredentials" ];
#       config = {
#         source = ./secrets/rocketchat-admin.sops.yaml;
#         keys = [ "username" "password" ];
#       };
#     };
#   };
#
# Usage reports: without a licence, Rocket.Chat 9.1 sends usage statistics to
# collector.rocket.chat once a day. When no report has got through for ten
# days, or none ever has, it stops people sending messages
# (ee/packages/license/src/AirGappedRestriction.ts upstream). A cluster
# without access to the internet needs a licence that allows it. Give a
# licence as `env.ROCKETCHAT_LICENSE`, a `secretKeyRef` source, or in the
# administration pages.
#
# Administrator: `adminCredentials` creates an administrator on the first
# start and does nothing once there is one. Change the password in Rocket.Chat
# afterwards. Set `env.ADMIN_EMAIL` to give the account an address.
#
# Settings: Rocket.Chat keeps its settings in MongoDB, and an administrator
# changes them in its pages. The package forces the settings it derives (the
# address, mail, file storage, metrics) with `OVERWRITE_SETTING_<id>` variables
# on every start. `env` takes more of them. Rocket.Chat writes each value to
# MongoDB, passwords included, and keeps it when the variable goes away. After
# the `smtp` dependency is removed, it goes on using the old mail server until
# an administrator clears that server in the administration pages.
#
# Setup wizard: `OVERWRITE_SETTING_Show_Setup_Wizard` defaults to "completed",
# so an administrator lands in the chat. Push notifications to phones and the
# app marketplace need the workspace registered with Rocket.Chat Cloud, which
# the administration pages offer.
#
# Files: after `s3Bucket` is added or removed, new files go to the new place
# and existing files stay where they are. Files in a bucket stay readable only
# while Rocket.Chat still has its settings and can reach it. Rocket.Chat
# fetches files from the bucket itself and passes them on, so browsers never
# need to reach the store. Another store that Rocket.Chat supports takes
# `env.OVERWRITE_SETTING_FileUpload_Storage_Type` and that store's settings.
#
# Changed logins: a new password in a `packages.secret` for the database, the
# mail server, or the bucket restarts Rocket.Chat. Kix cannot see a change in
# a `secret-ref` Secret, so restart the Deployment after one.
#
# Upgrades: a new version migrates the database when it starts, and the
# Recreate strategy stops the old pod first. Rocket.Chat does not undo
# migrations, so a deploy with an older major.minor version stops with
# `[K3398]`. To go back, restore a backup of the database from before the
# upgrade, then deploy the older version with `--accept-migrations`.
#
# Port for other pods: Rocket.Chat also listens on a random port for more pods
# of itself, with or without a licence. The package sets
# `MOLECULER_ENCRYPTION_SECRET` to the database password, so Rocket.Chat drops
# packets from anyone who does not have it.
#
# Network policy: the package allows TCP 443 to addresses outside the cluster,
# for usage reports, Rocket.Chat Cloud, push notifications, and link previews.
# It also allows the ports of a database, a mail server, and a bucket outside
# the cluster. Other ports (an LDAP server, a webhook on another port) need a
# policy of their own.
#
# `out`: the Service's `name`, `fqdn`, and `port` (3000), and `version`, the
# Rocket.Chat version `image.tag` names.
#
# Escape hatches: `env` for Rocket.Chat's variables and settings, and the
# instance's `partsOverlays` for probes, resources, and placement.
#
# Limits: one pod. Several pods tell each other about new messages only with a
# licence that has the `scalability` module, so without one a message would
# not reach people connected to another pod
# (ee/server/local-services/instance/service.ts upstream). A deploy that
# changes the pod disconnects everyone until the new pod is ready. Single
# sign-on through OpenID Connect also needs a licence, so the package takes no
# `oidc` dependency. The database password goes into a connection string
# as it is, so it must be made of letters, digits, `.`, `_`, `~`, and `-`.

{
  scope,
  lib,
  kix,
}:

let
  release = "9.1.3";
  name = scope.instanceName;
  ns = scope.namespaceName;

  httpPort = 3000;
  metricsPort = 9458;

  # The first start creates the schema, and a start after an upgrade migrates
  # it. Rocket.Chat waits up to 5 minutes for another pod's migration lock.
  startupSeconds = 900;

  mongodb = kix.contracts.experimental.mongodbDatabase;
  s3 = kix.contracts.s3Bucket;

  forced = id: "OVERWRITE_SETTING_${id}";
  # A variable named after a setting gives its first value, and the forced
  # form replaces it on each start. The package owns both.
  bothForms = lib.concatMap (id: [
    id
    (forced id)
  ]);
  force = lib.mapAttrs' (id: lib.nameValuePair (forced id));

  s3Settings = map (s: "FileUpload_S3_${s}") [
    "Bucket"
    "Region"
    "BucketURL"
    "ForcePathStyle"
    "AWSAccessKeyId"
    "AWSSecretAccessKey"
  ];
  s3ProxySettings = map (s: "FileUpload_S3_Proxy_${s}") [
    "Avatars"
    "Uploads"
    "UserDataFiles"
  ];
  # Return whether Rocket.Chat reads `variable` as a credential. The endings
  # and the names listed first cover the credentials among the settings
  # upstream marks `secret` (server/settings and ee/server/settings), those of
  # custom OAuth and SAML providers, and plain variables such as REG_TOKEN.
  isCredential =
    variable:
    let
      id = lib.toLower (lib.removePrefix "OVERWRITE_SETTING_" variable);
    in
    builtins.elem id [
      "initial_user"
      "accounts_registrationform_secreturl"
      "voip_teamcollab_turn_servers"
    ]
    ||
      builtins.match ".*(secret|password|passphrase|token|credentials|license|(access|api)_?key|(private|tls|signing|apn|apn_dev)_key)" id
      != null;

  smtpSettings = [
    "SMTP_Host"
    "SMTP_Port"
    "SMTP_Protocol"
    "SMTP_IgnoreTLS"
    "SMTP_Username"
    "SMTP_Password"
    "From_Email"
  ];
in
{
  meta = {
    name = "rocketchat";
    version = release;
    description = "Rocket.Chat, a team chat server, with its data in MongoDB";
    owner = "app-team";
    # Rocket.Chat's guide "Deploy with Kubernetes" asks for a Kubernetes
    # version that the Kubernetes project currently supports. These were 1.35
    # to 1.38 in January 2027. Nothing is known to fail outside that range, so
    # Kix only warns. Move `supported` with `release`.
    k8s.supported = {
      minVersion = "1.35";
      maxVersion = "1.38";
      source = "Rocket.Chat's guide \"Deploy with Kubernetes\", which asks for a currently supported Kubernetes version";
    };
    warnings.usageReportsOff.description = "Usage reports are off and env sets no licence. Without one, Rocket.Chat stops people sending messages";
    availability = {
      max = "none";
      reason = "Rocket.Chat 9.1 passes new messages between pods only with a licence that has the scalability module, so with several pods people would miss messages.";
    };
    network.intents.internet.egress = [
      {
        to = "world";
        ports = [
          {
            port = 443;
            protocol = "TCP";
          }
        ];
      }
    ];
  };

  deps = {
    mongodbDatabase = {
      contract = mongodb;
      assertions =
        dep:
        let
          version = dep.out.version or null;
        in
        lib.optional (version != null && lib.versionOlder version "7.0") {
          assertion = false;
          message = "The mongodbDatabase dependency runs MongoDB ${version}, and Rocket.Chat 9.1 stops at start on a version before 7.0.";
          fix = "Upgrade that MongoDB to 7.0 or later, one major version at a time. You can also set deps.mongodbDatabase to a database on a replica set that runs 7.0 or later, but the messages and files in the current database do not move with it.";
        };
    };
    s3Bucket.contract = s3;
    s3Bucket.assertions =
      dep:
      lib.optional ((dep.out.expireAfterDays or null) != null) {
        assertion = false;
        message = "The s3Bucket dependency deletes every object ${toString dep.out.expireAfterDays} days after it was written, so files people upload would disappear from their messages.";
        fix = "Turn off expiry on that bucket (on garage-bucket, remove lifecycle.expireAfterDays), or set deps.s3Bucket to another bucket.";
      }
      ++
        map
          (missing: {
            assertion = false;
            message = "The key of the s3Bucket dependency cannot ${missing} the bucket. Rocket.Chat stores uploads there and reads them back for each download.";
            fix = "Give the key read and write permission on the bucket.";
          })
          (
            lib.optional ((dep.out.permissions or { }).read or true == false) "read from"
            ++ lib.optional ((dep.out.permissions or { }).write or true == false) "write to"
          );
  };

  warnings =
    { config, ... }:
    lib.optional
      (
        let
          reporting = config.env.RC_DISABLE_STATISTICS_REPORTING or null;
        in
        builtins.isString reporting
        && lib.toLower reporting == "true"
        && !builtins.any (n: (config.env.${n} or null) != null) [
          "ROCKETCHAT_LICENSE"
          "Enterprise_License"
          "OVERWRITE_SETTING_Enterprise_License"
        ]
      )
      {
        rule = "usageReportsOff";
        option = "env";
        message = "env.RC_DISABLE_STATISTICS_REPORTING turns off usage reports, and env sets no ROCKETCHAT_LICENSE. Without a licence, Rocket.Chat 9.1 then stops people sending messages: at once on a new workspace, and on any other ten days after its last report.";
        fix = "Remove env.RC_DISABLE_STATISTICS_REPORTING, or set env.ROCKETCHAT_LICENSE.valueFrom.secretKeyRef = { name = kix.untrackedRef \"<secret>\"; key = \"<key>\"; }. If you entered the licence in Rocket.Chat's administration pages, accept package.rocketchat.usageReportsOff for this instance in scorecard.exceptions.";
      };

  options = {
    image = kix.options.image {
      repository = "docker.io/rocketchat/rocket.chat";
      tag = release;
      digest = "sha256:3026b78567d4795a9f61e422b632e3b35e671813cd35aa6264b56f66590670cf";
    };
    # Node.js sizes its heap from the memory limit.
    resources = kix.options.resources {
      requests = {
        cpu = "500m";
        memory = "1Gi";
      };
      limits = {
        cpu = "2";
        memory = "4Gi";
      };
    };
    env = kix.options.env // {
      description = "Extra environment variables for Rocket.Chat: a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. `OVERWRITE_SETTING_<id>` sets a Rocket.Chat setting on every start. `ROOT_URL` replaces the routed URL. `OVERWRITE_SETTING_Show_Setup_Wizard` defaults to \"completed\", `EVENT_LOOP_LAG_MS` to \"1000\", and, without an `s3Bucket` dependency, `OVERWRITE_SETTING_FileUpload_Storage_Type` to \"GridFS\". Null removes any of them.";
    };
    ingress = kix.options.ingress;
    mail = kix.contracts.smtp.options;
    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        mongodbDatabase,
        adminCredentials,
        s3Bucket ? null,
        smtp ? null,
        ...
      }:
      let
        db = mongodbDatabase.out;

        admin = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "adminCredentials";
          dep = adminCredentials;
          keys = [
            "username"
            "password"
          ];
        };

        relay = kix.contracts.smtp.helpers.settings {
          inherit scope smtp;
          inherit (config.mail) from;
        };
        relayLogin = if relay == null then null else relay.credentials;
        # Rocket.Chat's mailer (nodemailer) goes on without TLS when the
        # server does not offer STARTTLS, and the settings have no way to
        # require it (server/configuration/configureSMTP.ts upstream).
        _relayCheck =
          if relayLogin != null && relay.tls == "starttls" then
            scope.fail {
              dependency = "smtp";
              message = "The smtp dependency has tls = \"starttls\" and a login. Rocket.Chat sends the password without encryption when the server does not offer STARTTLS, so anyone who can change the traffic on the way could read it.";
              fix = "Use the mail server's implicit TLS port: tls = \"implicit\" and port = \"465\" on the smtp instance.";
            }
          else
            null;

        literalCredentials = builtins.filter (n: isCredential n && builtins.isString config.env.${n}) (
          builtins.attrNames config.env
        );
        _credentialCheck =
          if literalCredentials != [ ] then
            scope.fail {
              option = "env";
              message = "env sets ${lib.concatStringsSep ", " literalCredentials} to a literal string, which would be readable in Kix's local store and in the Deployment.";
              fix = "Create a Secret that holds the value, for example with kubectl, and set env.${builtins.head literalCredentials}.valueFrom.secretKeyRef = { name = kix.untrackedRef \"<secret>\"; key = \"<key>\"; }.";
            }
          else
            null;

        # Metrics are on or off by `metrics.enabled` alone, so wiring a
        # prometheus dependency does not change the pod.
        metricsOn = config.metrics.enabled;

        rootUrl = if (config.env.ROOT_URL or null) != null then config.env.ROOT_URL else self.exposure.url;

        bucket = if s3Bucket == null then null else s3Bucket.out;
        bucketEndpoint = if bucket == null then null else kix.endpoints.parseUrl bucket.url;

        # Allow these rules for addresses outside the cluster, beside the
        # package's static intent, which opens 443.
        outsideEgress =
          suffix: rules:
          kix.operandPolicy (
            {
              inherit scope;
              name = "${name}-${suffix}";
              operandOf = null;
              selector = self.deployment.out.selector;
            }
            // rules
          );
        # Whether an address is outside the cluster on a port that the static
        # intent does not open.
        needsRule = e: !kix.endpoints.isClusterHost clusterConfig.clusterDomain e.host && e.port != 443;

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            defaults = {
              ROOT_URL = rootUrl;
              # Rocket.Chat keeps the address of its first start in MongoDB,
              # so a new host reaches links and mail only when it is forced.
              ${forced "Site_Url"} = rootUrl;
              ${forced "Show_Setup_Wizard"} = "completed";
              # /readyz fails when, since the last probe, more than 1% of
              # the event loop's samples were over 70 ms late, as under
              # sustained load (server/routes/health.ts upstream). With a
              # single pod, that would take the chat away from everyone.
              EVENT_LOOP_LAG_MS = "1000";
              # Rocket.Chat listens on a random port for other pods, and
              # without a key it accepts packets there from anyone
              # (ee/server/local-services/instance/getEncryption.ts
              # upstream). There are no other pods, so no second program has
              # to know the key.
              MOLECULER_ENCRYPTION_SECRET = db.credentials.out.keyRef "password";
            }
            // lib.optionalAttrs (bucket == null) {
              # Rocket.Chat keeps a removed bucket's settings in MongoDB and
              # would go on writing files there.
              ${forced "FileUpload_Storage_Type"} = "GridFS";
            };
            owned = [
              {
                vars.MONGO_URL = mongodb.helpers.connectionString {
                  dep = mongodbDatabase;
                  usernameVar = "MONGODB_USERNAME";
                  passwordVar = "MONGODB_PASSWORD";
                };
                names = [
                  "MONGODB_USERNAME"
                  "MONGODB_PASSWORD"
                ];
                from = "the mongodbDatabase dependency";
                fix = "Remove it from env. To use another database, change deps.mongodbDatabase.";
              }
              {
                names = [ "MONGO_OPLOG_URL" ];
                reason = "Rocket.Chat connects to MongoDB with MONGO_URL alone.";
              }
              {
                vars = {
                  ADMIN_USERNAME = admin.out.keyRef "username";
                  ADMIN_PASS = admin.out.keyRef "password";
                };
                from = "the adminCredentials dependency";
                fix = "Remove it from env. To use another login, change deps.adminCredentials.";
              }
              {
                vars = {
                  PORT = toString httpPort;
                  BIND_IP = "0.0.0.0";
                };
                from = "the package, so the Service and the probes match the container";
              }
              {
                vars = force { Prometheus_Enabled = lib.boolToString metricsOn; };
                names = bothForms [ "Prometheus_Enabled" ];
                from = "the metrics.enabled option";
                fix = "Remove it from env, and set metrics.enabled.";
              }
              {
                vars = lib.optionalAttrs metricsOn { PROMETHEUS_PORT = toString metricsPort; };
                names = [ "PROMETHEUS_PORT" ] ++ bothForms [ "Prometheus_Port" ];
                reason = "This package serves Rocket.Chat's metrics on port ${toString metricsPort} while metrics.enabled is true.";
              }
            ]
            ++ lib.optional (relay != null) {
              vars = force (
                {
                  SMTP_Host = relay.host;
                  SMTP_Port = relay.port;
                  SMTP_Protocol = if relay.tls == "implicit" then "smtps" else "smtp";
                  SMTP_IgnoreTLS = lib.boolToString (relay.tls == "none");
                  From_Email = relay.from;
                }
                // (
                  if relayLogin != null then
                    {
                      SMTP_Username = relayLogin.out.keyRef "username";
                      SMTP_Password = relayLogin.out.keyRef "password";
                    }
                  else
                    # Clear a login that an earlier start wrote to MongoDB.
                    {
                      SMTP_Username = "";
                      SMTP_Password = "";
                    }
                )
              );
              names = bothForms smtpSettings;
              from = "the smtp dependency";
              fix = "Remove it from env. To use another mail server, change deps.smtp, and to change the sender, set mail.from.";
            }
            ++ lib.optional (bucket != null) {
              vars = force {
                FileUpload_Storage_Type = "AmazonS3";
                FileUpload_S3_Bucket = bucket.bucket;
                FileUpload_S3_Region = bucket.region;
                FileUpload_S3_BucketURL = bucket.url;
                FileUpload_S3_ForcePathStyle = lib.boolToString (bucket.pathStyle or false);
                FileUpload_S3_AWSAccessKeyId = bucket.credentials.out.keyRef "accessKeyId";
                FileUpload_S3_AWSSecretAccessKey = bucket.credentials.out.keyRef "secretAccessKey";
              };
              names = bothForms ([ "FileUpload_Storage_Type" ] ++ s3Settings);
              from = "the s3Bucket dependency";
              fix = "Remove it from env. To use another bucket, change deps.s3Bucket.";
            }
            ++ lib.optional (bucket != null) {
              vars = force (lib.genAttrs s3ProxySettings (_: "true"));
              names = bothForms s3ProxySettings;
              reason = "Rocket.Chat passes the bucket's files on itself, so that browsers never need to reach the store.";
            };
          } config.env
        );

        httpProbe = path: {
          httpGet = {
            inherit path;
            port = "http";
          };
        };
      in
      builtins.seq _relayCheck (
        builtins.seq _credentialCheck {
          databaseCa = mongodb.helpers.caConfigMap {
            inherit scope;
            dep = mongodbDatabase;
          };

          deployment =
            {
              inherit name;
              dataVersion = kix.image.minorVersion config.image;
              spec = {
                replicas = 1;
                strategy.type = "Recreate";
                progressDeadlineSeconds = startupSeconds + 60;
                selector.matchLabels = scope.selectorLabels;
                # Rocket.Chat reads these once at start. A Secret that Kix
                # does not build has no hash. The administrator's login has
                # no entry, because it only matters on the first start.
                template.metadata.annotations = kix.checksums {
                  database = db.credentials;
                  database-ca = self.databaseCa;
                  smtp = relayLogin;
                  s3 = if bucket == null then null else bucket.credentials;
                };
                template.spec = {
                  automountServiceAccountToken = false;
                  # A Service named like one of Rocket.Chat's variables would
                  # otherwise set it.
                  enableServiceLinks = false;
                  # The Kubernetes default.
                  terminationGracePeriodSeconds = 30;
                  # The image's user.
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 65533;
                    runAsGroup = 65533;
                    fsGroup = 65533;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    (
                      {
                        name = "rocketchat";
                        image = kix.image.ref config.image;
                        # MONGO_URL refers to these two, and the kubelet
                        # expands only variables that come earlier.
                        env =
                          db.credentials.out.mkEnv {
                            MONGODB_USERNAME = "username";
                            MONGODB_PASSWORD = "password";
                          }
                          ++ env;
                        ports = [
                          (kix.port "http" httpPort)
                        ]
                        ++ lib.optional metricsOn (kix.port "metrics" metricsPort);
                        # The server listens once the migrations are done.
                        startupProbe = httpProbe "/health" // {
                          periodSeconds = 10;
                          timeoutSeconds = 5;
                          failureThreshold = startupSeconds / 10;
                        };
                        # /livez asks MongoDB, so an outage of the database
                        # would restart the pod. /health does not.
                        livenessProbe = httpProbe "/health" // {
                          periodSeconds = 10;
                          timeoutSeconds = 5;
                          failureThreshold = 6;
                        };
                        readinessProbe = httpProbe "/readyz" // {
                          periodSeconds = 10;
                          timeoutSeconds = 5;
                          failureThreshold = 3;
                        };
                        inherit (config) resources;
                        securityContext = {
                          allowPrivilegeEscalation = false;
                          readOnlyRootFilesystem = true;
                          capabilities.drop = [ "ALL" ];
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
            |> kix.withMounts [
              # Imports, data exports, and uploads on their way to the store.
              (kix.mount.emptyDir {
                name = "tmp";
                mountPath = "/tmp";
                sizeLimit = "4Gi";
              })
              # The image declares a volume here. Files go to MongoDB or S3.
              (kix.mount.emptyDir {
                name = "uploads";
                mountPath = "/app/uploads";
                sizeLimit = "1Gi";
              })
              (
                if self.databaseCa == null then
                  null
                else
                  kix.mount.configMap self.databaseCa {
                    name = "database-ca";
                    mountPath = mongodb.helpers.caDirectory;
                    readOnly = true;
                  }
              )
            ]
            |> scope.mkDeployment;

          service = self.deployment |> kix.service.fromWorkload { inherit name; } |> scope.mkResource;

          mailEgress = kix.contracts.smtp.helpers.egressPolicy {
            inherit scope;
            smtp = relay;
            name = "${name}-mail-egress";
            selector = self.deployment.out.selector;
          };

          # Kix derives egress to a database or a bucket inside the cluster
          # from the addresses in the pod's variables.
          # The database stays open by port: the driver connects to the names
          # that the replica set gives, and these can differ from `db.hosts`.
          databaseEgress = outsideEgress "database-egress" {
            outside = map (e: e.port) (
              builtins.filter needsRule (
                map (h: kix.endpoints.parseHostPort (builtins.unsafeDiscardStringContext h)) db.hosts
              )
            );
          };
          bucketEgress =
            if bucket != null && needsRule bucketEndpoint then
              outsideEgress "bucket-egress" {
                outside = s3.helpers.outside {
                  inherit scope;
                  inherit (clusterConfig) clusterDomain;
                  dep = s3Bucket;
                };
              }
            else
              null;

          root = {
            resource = self.service;
            out.version = kix.image.version config.image;
          };
        }
      )
    )
    (kix.expose {
      service = "service";
      # Rocket.Chat enforces its own limit, the setting FileUpload_MaxFileSize.
      defaultAnnotations."nginx.ingress.kubernetes.io/proxy-body-size" = "0";
      # Files pass through Rocket.Chat, and can take longer than Envoy's
      # default of 15 seconds.
      timeouts.request = "0s";
    })
    (kix.monitor {
      service = "service";
      alerts.RocketChatDown = {
        expr = kix.targetDownExpr {
          by = [
            "namespace"
            "job"
          ];
          selector = "namespace=\"${ns}\",job=\"${name}\"";
        };
        "for" = "10m";
        severity = "critical";
        summary = "Rocket.Chat is down.";
        description = "Rocket.Chat ${ns}/${name} has not answered Prometheus for 10 minutes. It is probably down, so people cannot chat. Check the pod of the Deployment ${name} in namespace ${ns} and its log. A start after an upgrade can take several minutes while the database migrates.";
      };
    })
  ];
}
