# glitchtip: GlitchTip, an error tracker that speaks Sentry's protocol, with
# its data in PostgreSQL.
#
# Installs a Deployment and a Service on port 8000, and a route through
# `kix.expose` when the cluster has an ingress controller or a gateway and the
# instance has a host (`ingress.host`, or the cluster's `cluster.domain`).
# GlitchTip puts its own address into mail and into the DSN it gives each
# project, so without a route the build fails unless `env.GLITCHTIP_URL` gives
# one. Each pod serves the web pages, takes in events, and runs the background
# tasks and the schedule. GlitchTip 7 has no separate worker.
#
# Dependencies:
#   database (required)          a PostgreSQL database and role honouring the
#                                Postgres database contract
#                                (kix.contracts.postgresDatabase), such as
#                                cnpg-database, on PostgreSQL 15 or later. The
#                                package asks it for the pg_trgm extension.
#   secretKey (required)         a secret with key `key`, a long random string
#                                that signs sessions and password reset links.
#   s3Bucket or storage          where uploaded files go, such as source maps
#   (exactly one)                and debug symbols: an S3 bucket
#                                (kix.contracts.s3Bucket), such as
#                                garage-bucket, or a persistent volume claim.
#   adminCredentials (optional)  a secret with the keys `email` and
#                                `password` for the first administrator; see
#                                "Accounts".
#   smtp (optional)              a mail server (kix.contracts.smtp) for alerts,
#                                invitations, and password resets. Without it,
#                                GlitchTip hides everything that needs mail.
#   prometheus (optional)        a ServiceMonitor and an alert, while
#                                `metrics.enabled` is true.
#
# Minimal instances, with a cnpg-cluster `postgres` in the namespace `data`
# (clusters/test-glitchtip.nix has the same ones):
#
#   instances.errors = {
#     glitchtip = {
#       package = packages.experimental.glitchtip;
#       config.ingress.host = "errors.example.org";
#     };
#     glitchtip-db = {
#       package = packages.experimental.cnpg-database;
#       deps.postgres = ref.data.postgres;
#       deps.password = ref.errors.glitchtip-db-password;
#     };
#     glitchtip-db-password = {
#       package = packages.secret;
#       config = { source = ./secrets/glitchtip-db.sops.yaml; keys = [ "password" ]; };
#     };
#     glitchtip-files = {
#       package = packages.persistent-volume-claim;
#       aliases = [ "storage" ];
#       config.size = "10Gi";
#     };
#     glitchtip-key = {
#       package = packages.secret;
#       aliases = [ "secretKey" ];
#       config = { source = ./secrets/glitchtip-key.sops.yaml; keys = [ "key" ]; };
#     };
#     glitchtip-admin = {
#       package = packages.secret;
#       aliases = [ "adminCredentials" ];
#       config = {
#         source = ./secrets/glitchtip-admin.sops.yaml;
#         keys = [ "email" "password" ];
#       };
#     };
#   };
#
# Accounts: sign-up is closed unless `registration` is true. GlitchTip still
# lets the first visitor create an account while it has no users, so wire
# `adminCredentials` before the first deploy. The migrations of an empty
# database then create that administrator. The secret does nothing on a
# database that GlitchTip has already set up. Change the password in GlitchTip
# afterwards. While there is no organization, every user can create the first
# one. After that, only an administrator can. Single sign-on providers are set
# in the administration pages, under `/admin/`. While sign-up is closed, a
# person needs an account first and connects the provider to it in their
# profile. `env.ENABLE_SOCIAL_APPS_USER_REGISTRATION = "true"` lets a provider
# create accounts. A provider that belongs to an organization can always create
# them.
#
# Uptime monitoring: people can ask GlitchTip to check any address, so the
# network policy lets the pods reach every TCP port of public addresses, and no
# address in a private network or of a cloud's metadata server. One exception:
# when the database, the bucket, or the mail server is outside the cluster, a
# second policy opens its port to every address, also private ones. Nodes and
# pods usually have private addresses. Under an enforcer other than Cilium, a
# node with a public address counts as public unless the cluster declares its
# range. With `uptimeMonitoring = false`, GlitchTip hides the feature and the
# policy allows only port 443 of public addresses, for webhooks and sign-in. To
# check private addresses, set
# `env.GLITCHTIP_UPTIME_ALLOW_PRIVATE_IPS = "true"` and add a network policy
# that allows them. A webhook at a private address needs
# `env.GLITCHTIP_ALLOW_PRIVATE_IPS = "true"` and a policy, and a sign-in
# provider there needs a policy.
#
# Retention: every day at 05:00 UTC, GlitchTip deletes events, transactions,
# logs, uptime checks, and uploaded files older than 90 days
# (`env.GLITCHTIP_RETENTION_DAYS`). It keeps events in PostgreSQL partitions of
# one day each and uptime checks in partitions of one week, and drops whole
# partitions, so checks can stay up to a week longer. An issue goes a week
# after its last event has gone, and a release after 365 days
# (`env.GLITCHTIP_RELEASE_RETENTION_DAYS`). Files go by the day of their
# upload, also when their release still runs, so upload the source maps again
# or raise `env.GLITCHTIP_FILE_RETENTION_DAYS` for a release that stays longer.
# The size of the database therefore follows the number of events in 90 days.
#
# PostgreSQL locks: a page that reads all partitions takes a lock on each one
# and on its indexes. PostgreSQL's default `max_locks_per_transaction` of 64
# was enough in a test with 90 days of partitions. With 365 days, pages failed
# with "out of shared memory", and deleting an organization reported success
# and deleted nothing. A value of 512 removed both errors. Set it when you
# raise the retention, which is what upstream recommends for every install. On
# cnpg-cluster it is
# `extraSpec.postgresql.parameters.max_locks_per_transaction = "512"`, and
# PostgreSQL restarts to apply it. Kix cannot see the server's value.
#
# Connections: each pod opens up to 20 connections to PostgreSQL
# (`env.DATABASE_POOL_MAX_SIZE`). Count one pod more than the replicas, because
# a single pod with a bucket stays until its replacement serves.
#
# Copies: with a bucket, availability above `none` gives two pods, and updates
# replace them one after the other. All pods take events and tasks, and a lock
# in the database keeps the schedule to one of them. With a claim there is one
# pod, and an update stops it before it starts the new one. GlitchTip is then
# down until the migrations are done and the new pod serves, about a minute
# when there is little to migrate. SDKs drop the events they cannot deliver, so
# events of that time are lost.
#
# Queue: the task queue, the cache, and the sessions are in PostgreSQL. In a
# test, two pods took in about 700 small events a second this way. A pod that
# stops can leave a few events behind: they stay in the table `db_queuedtask`
# with the status `PROCESSING`, because GlitchTip looks for such tasks only
# under the pod's own name. This SQL statement hands the tasks of stopped pods
# to the running ones:
#
#   UPDATE db_queuedtask SET status = 'QUEUED', worker_id = NULL
#   WHERE status = 'PROCESSING' AND worker_id NOT IN (
#     SELECT value FROM db_vtaskmetadata
#     WHERE key LIKE 'worker_alive:%' AND expires_at > now());
#
# Run it when no pod is stopping and PostgreSQL has answered for a minute. A
# pod counts as stopped when it has not reported to the database for 15
# seconds, and a pod that is stopping, or that could not reach the database,
# may still be working on its tasks. They would run twice, and GlitchTip would
# count those events twice in its statistics.
#
# A container that restarts in the same pod, for example after it ran out of
# memory, is another case. GlitchTip then gives the tasks it had the status
# `FAILED`, or leaves them as `PROCESSING` under the name of the new process.
# The statement finds neither. For the second kind, delete the pod, wait until
# it is gone, and run the statement a minute later.
#
# GlitchTip can keep the queue in a Valkey instead, and the package does not
# offer that: GlitchTip then holds events in memory for up to two seconds, and
# every pod that stops, also in an update, loses them for good. An install that
# needs more events a second can set `env.VALKEY_URL` from a secret and add a
# network policy for it. Give each GlitchTip a Valkey of its own, because two
# on one take each other's events. The switch, in either direction, leaves
# behind the events that still wait in the old queue, and everybody signs in
# again.
#
# Files: give each GlitchTip a bucket of its own, or a folder of its own in it
# (`env.AWS_LOCATION`). Two that share a folder delete each other's files. To
# move from a claim to a bucket, stop uploads, copy the folder `file_blobs` on
# the claim to `uploads/file_blobs` in the bucket (below `env.AWS_LOCATION`
# when you set it), and then change the dependency. Kix does not notice when
# the files were left behind.
#
# Mail: GlitchTip sends each alert once. While the mail server does not answer,
# GlitchTip marks the alert as sent, logs nothing, and does not try again. The
# error is still in GlitchTip.
#
# Metrics: `metrics.enabled` turns on `/metrics`, which GlitchTip serves on the
# port of its web pages without a login. The route then answers `/metrics` with
# a redirect to the start page. An Ingress has no standard way to do that, so
# the build refuses metrics behind one.
#
# Backup: the database, the bucket or the claim, and the secret key belong
# together. Without the files, events stay readable but new ones from minified
# code no longer show source lines. With another secret key, everybody has to
# sign in again.
#
# Upgrades: the `migrate` init container migrates the database before a pod
# starts to serve, and a lock in the database lets one container migrate at a
# time. With a bucket, pods of the old version keep serving during that time.
# With a claim, GlitchTip is down during it. In a test, 6.2.6 served and took
# in events on the schema of 7.0.3 without an error. A large database can take
# longer to migrate than `kix deploy` waits, so give the deploy more time with
# `--timeout 35m`. GlitchTip has no way to undo a migration, and patch releases
# have migrations too, so a deploy with an older version stops with `[K3398]`.
# To go back, restore a backup of the database from before the upgrade, then
# deploy the older version with `--accept-migrations`.
#
# This package runs GlitchTip 7 only and refuses another major version. To
# bring in an older database, stop the old GlitchTip, make a backup, and run
# `./bin/run-migrate.sh` of each of these images in turn against it: 4.0.12,
# 4.2.10, 5.2.1, 6.2.6, and then this package. Leaving out 5.2.1 fails. Two
# steps drop events without an error unless you raise their limits: 4.0.12
# keeps 1000 events for each issue and 50000 in all
# (`EVENT_PER_ISSUE_MIGRATION_LIMIT` and `ISSUE_EVENT_MIGRATION_LIMIT`), and
# 6.2.6 keeps the newest 1000 in all (`GLITCHTIP_MIGRATION_EVENT_LIMIT`). With
# higher limits, a test database of 3.3.2 kept all 5500 events. After 4.0.12,
# an error that 3.3.2 already knew opens one new issue.
#
# `out`: the Service's `name`, `fqdn`, and `port` (8000), and `version`, the
# GlitchTip version `image.tag` names.
#
# Escape hatches: `env` for GlitchTip's settings, and the instance's
# `partsOverlays` for probes, resources, and placement.
#
# Not supported: cold storage of old events (DuckDB), a second database for
# reads or for maintenance, and the IAM login of Amazon RDS.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "7.0.3";
  name = scope.instanceName;
  ns = scope.namespaceName;

  httpPort = 8000;

  # The init container waits up to 15 minutes for another pod's migration, and
  # then runs its own check.
  migrateSeconds = 1800;

  s3 = kix.contracts.s3Bucket;

  # GlitchTip also reads the value of X from the file that X_FILE names.
  withFiles = lib.concatMap (n: [
    n
    "${n}_FILE"
  ]);

  # Return whether GlitchTip or a mail provider's library reads `variable` as
  # a credential. The URLs of servers hold a password.
  isCredential =
    variable:
    builtins.match ".*(SECRET|PASSWORD|TOKEN|(DATABASE|EMAIL|VALKEY|REDIS)_URL|(SECRET|PRIVATE|API|ACCESS|ACCOUNT|SIGNING|SERVER|WEBHOOK)_KEY)" variable
    != null;
in
{
  meta = {
    name = "glitchtip";
    version = release;
    description = "GlitchTip, an error tracker that speaks Sentry's protocol, with its data in PostgreSQL";
    owner = "app-team";
    warnings.firstVisitor.description = "No `adminCredentials` secret creates the first administrator, so the first visitor can create an account";
  };

  warnings =
    { config, deps, ... }:
    lib.optional (!config.registration && (deps.adminCredentials or null) == null) {
      rule = "firstVisitor";
      option = "registration";
      message = "registration is false, but GlitchTip still lets the first visitor create an account while it has no users, and no adminCredentials secret creates one.";
      fix = "Add a secret with the keys email and password and connect it with deps.adminCredentials. If GlitchTip already has users, accept this warning in scorecard.exceptions.";
    };

  deps = {
    # GlitchTip's first migration runs CREATE EXTENSION pg_trgm.
    database = kix.contracts.postgresDatabase.helpers.requestExtensions [ "pg_trgm" ];
    s3Bucket.assertions =
      dep:
      s3.assertions dep
      ++ lib.optional ((dep.out.expireAfterDays or null) != null) {
        assertion = false;
        message = "The s3Bucket dependency deletes every object ${toString dep.out.expireAfterDays} days after it was written, so source maps would disappear while their release is still in use.";
        fix = "Turn off expiry on that bucket (on garage-bucket, remove lifecycle.expireAfterDays), or set deps.s3Bucket to another bucket.";
      }
      ++
        map
          (missing: {
            assertion = false;
            message = "The key of the s3Bucket dependency cannot ${missing} the bucket. GlitchTip stores uploaded files there and reads them back.";
            fix = "Give the key read and write permission on the bucket.";
          })
          (
            lib.optional ((dep.out.permissions or { }).read or true == false) "read from"
            ++ lib.optional ((dep.out.permissions or { }).write or true == false) "write to"
          );
  };

  options = {
    image = kix.options.image {
      repository = "docker.io/glitchtip/glitchtip";
      tag = release;
      digest = "sha256:c25e1eb4cfdab78e58a9a32e6a91e2ba883151c3424ae82673b275318436150a";
      description = "The GlitchTip image, for the server and for the init container that migrates the database.";
    };
    # Upstream's chart sets the same values.
    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "256Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
      description = "Requests and limits of the server and of the init container. GlitchTip skips an uploaded source map or symbol file that would need more than 40% of the memory limit, so large ones need a higher limit.";
    };
    registration = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Let anyone who can open GlitchTip create an account. When false, people join by invitation, and while there are no users at all, the first visitor can still create one unless adminCredentials did.";
    };
    uptimeMonitoring = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Offer uptime monitors, and let the pods connect to every TCP port of public addresses for them. When false, GlitchTip hides monitors, and the pods can reach only port 443 of public addresses.";
    };
    env = kix.options.env // {
      description = "Extra environment variables for GlitchTip: a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. `GLITCHTIP_URL` replaces the routed URL. `ALLOWED_HOSTS` and `CSRF_TRUSTED_ORIGINS` default to the hosts of the route and of the Service. Null removes a default.";
    };
    ingress = kix.options.ingress;
    mail = kix.contracts.smtp.options;
    metrics = kix.options.monitor // {
      enabled = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Turn on GlitchTip's /metrics endpoint, with a ServiceMonitor and an alert when a prometheus dependency is present. GlitchTip serves it on its public port without a login, so this needs a Gateway, where the route keeps /metrics private, or no route.";
      };
    };
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        database,
        secretKey,
        s3Bucket ? null,
        storage ? null,
        adminCredentials ? null,
        smtp ? null,
        ...
      }:
      let
        pg = database.out;
        onBucket = s3Bucket != null;
        bucket = if onBucket then s3Bucket.out else null;
        instanceOf = dep: "${dep._meta.namespaceName or "?"}/${dep._meta.instanceName or "?"}";

        _filesCheck =
          if onBucket && storage != null then
            scope.fail {
              dependency = "storage";
              message = "This instance has deps.s3Bucket (${instanceOf s3Bucket}) and deps.storage (${instanceOf storage}). GlitchTip keeps uploaded files in one place and would ignore the claim, so the files already on it would no longer be found.";
              fix = "To keep the files on the claim, set aliases = [ ] on ${instanceOf s3Bucket}. To use the bucket, first copy the folder file_blobs on the claim to uploads/file_blobs in the bucket, then set aliases = [ ] on ${instanceOf storage}. Remove any deps line that names the one you stop using.";
            }
          else if !onBucket && storage == null then
            scope.fail {
              dependency = "s3Bucket";
              message = "This instance has no deps.s3Bucket and no deps.storage, so GlitchTip has nowhere to keep uploaded files, such as source maps.";
              fix = "Add a bucket instance, such as garage-bucket, or a persistent-volume-claim instance to this namespace. A bucket allows more than one GlitchTip pod.";
            }
          else
            null;

        literalCredentials = builtins.filter (
          n: isCredential n && builtins.isString config.env.${n} && config.env.${n} != ""
        ) (builtins.attrNames config.env);

        # The migrations of this package's release would run on the data of
        # another major version without the steps in the header.
        imageVersion = kix.image.version config.image;
        _versionCheck =
          if imageVersion == null then
            scope.fail {
              option = "image.tag";
              message = "image.tag is \"${toString config.image.tag}\", which names no version Kix can read. Kix compares versions to stop a deploy of an older GlitchTip on a newer database.";
              fix = "Set image.tag to a ${lib.versions.major release}.x version, such as ${release} or ${release}-mirror, or remove image to run ${release}.";
            }
          else if lib.versions.major imageVersion != lib.versions.major release then
            scope.fail {
              option = "image.tag";
              message = "image.tag names GlitchTip ${imageVersion}, and this package runs GlitchTip ${lib.versions.major release} only.";
              fix = "Set image.tag to a ${lib.versions.major release}.x version, or remove image to run ${release}.";
            }
          else
            null;
        _credentialCheck =
          if literalCredentials != [ ] then
            scope.fail {
              option = "env";
              message = "env sets ${lib.concatStringsSep ", " literalCredentials} to a literal string. It can hold a credential, which would be readable in Kix's local store and in the Deployment.";
              fix = "Create a Secret that holds the value, for example with kubectl, and set env.${builtins.head literalCredentials}.valueFrom.secretKeyRef = { name = kix.untrackedRef \"<secret>\"; key = \"<key>\"; }.";
            }
          else
            null;

        # Forced by the variable and not by the attribute set below, because
        # `self.exposure` needs the names in that set.
        _metricsCheck =
          if config.metrics.enabled && self.exposure.writesIngress then
            scope.fail {
              option = "metrics.enabled";
              message = "metrics.enabled is true, and this instance has a route through an Ingress. GlitchTip serves /metrics on the port of its web pages without a login, so anyone who can open GlitchTip could read how many organizations, projects, and events it has.";
              fix = "Set metrics.enabled = false. To keep the metrics, route this instance only through a Gateway, where Kix keeps /metrics off the route. When the cluster has both a Gateway and ingress-nginx, set aliases = [ ] on both, name neither instance gateway or ingressNginx, and set deps.gateway or deps.ingressNginx on each instance with a route.";
            }
          else
            null;

        signingKey = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "secretKey";
          dep = secretKey;
          keys = [ "key" ];
        };
        admin = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "adminCredentials";
          dep = adminCredentials;
          keys = [
            "email"
            "password"
          ];
        };

        relay = kix.contracts.smtp.helpers.settings {
          inherit scope smtp;
          inherit (config.mail) from;
        };
        relayLogin = if relay == null then null else relay.credentials;

        siteUrl =
          if builtins.isString (config.env.GLITCHTIP_URL or null) then
            config.env.GLITCHTIP_URL
          else
            self.exposure.url;
        site = kix.endpoints.parseUrl siteUrl;
        # Django compares the browser's Origin header, which has no path.
        siteOrigin =
          let
            found = builtins.match "(https?://[^/]+).*" siteUrl;
          in
          if found == null then
            scope.fail {
              option = "env.GLITCHTIP_URL";
              message = "env.GLITCHTIP_URL is \"${siteUrl}\", which does not start with http:// or https://. GlitchTip puts it into mail and into the DSN of each project.";
              fix = "Set env.GLITCHTIP_URL to the full address, such as https://errors.example.org.";
            }
          else
            builtins.head found;
        extraHosts = config.ingress.extraHosts;

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            defaults = {
              GLITCHTIP_URL = siteUrl;
              # GlitchTip adds POD_IP, which the probes and Prometheus use.
              ALLOWED_HOSTS = lib.concatStringsSep "," (
                lib.unique (
                  lib.optional (site != null) site.host
                  ++ extraHosts
                  ++ [
                    name
                    "${name}.${ns}"
                    "${name}.${ns}.svc"
                    "${name}.${ns}.svc.${clusterConfig.clusterDomain}"
                  ]
                )
              );
              # TLS ends before the pod, so Django sees http and would refuse
              # the https origin of its own pages.
              CSRF_TRUSTED_ORIGINS = lib.concatStringsSep "," (
                [ siteOrigin ] ++ map (h: "${if site == null then "https" else site.scheme}://${h}") extraHosts
              );
              # Encrypts, and does not check the server's certificate.
              DATABASE_SSLMODE = if (pg.tls or null) == true then "require" else null;
              # Caches of source maps and symbols, kept from the bucket on the
              # node's disk. On a claim GlitchTip reads them in place.
              GLITCHTIP_SYMBOLICATION_DISK_CACHE_DIR = if onBucket then "/tmp/symbolication" else null;
              GLITCHTIP_SYMBOLICATION_DISK_CACHE_MB = if onBucket then "1024" else null;
            };
            owned = [
              {
                vars = {
                  DATABASE_HOST = pg.host;
                  DATABASE_PORT = toString pg.port;
                  DATABASE_NAME = pg.database;
                  DATABASE_USER = pg.credentials.out.keyRef "username";
                  DATABASE_PASSWORD = pg.credentials.out.keyRef "password";
                };
                names = withFiles [
                  "DATABASE_URL"
                  "DATABASE_HOST"
                  "DATABASE_PORT"
                  "DATABASE_NAME"
                  "DATABASE_USER"
                  "DATABASE_PASSWORD"
                ];
                from = "the database dependency";
                fix = "Remove it from env. To use another database, change deps.database.";
              }
              {
                vars.SECRET_KEY = signingKey.out.keyRef "key";
                names = withFiles [ "SECRET_KEY" ];
                from = "the secretKey dependency";
                fix = "Remove it from env. To use another key, change deps.secretKey.";
              }
              {
                names = [
                  "REDIS_URL"
                  "REDIS_HOST"
                  "VALKEY_HOST"
                ];
                reason = "The package keeps the queue in PostgreSQL through VALKEY_URL.";
                fix = "Remove it from env. To use a Valkey all the same, set env.VALKEY_URL from a secret.";
              }
              {
                names = [
                  "INITIAL_USER_EMAIL"
                  "INITIAL_USER_PASSWORD"
                  "INITIAL_USER_AUTH_TOKEN"
                ];
                reason = "GlitchTip reads it only while it sets up an empty database, in the init container.";
                fix = "Remove it from env, and set deps.adminCredentials to a secret with the keys email and password.";
              }
              {
                vars.POD_IP.valueFrom.fieldRef.fieldPath = "status.podIP";
                from = "the package, so that the probes pass GlitchTip's check of the host name";
              }
              {
                vars.PORT = toString httpPort;
                names = [
                  "GRANIAN_PORT"
                  "GRANIAN_HOST"
                ];
                from = "the package, so the Service and the probes match the container";
              }
              {
                vars.SKIP_INIT = "true";
                from = "the package, because the init container migrates the database";
              }
              {
                names = [ "SERVER_ROLE" ];
                reason = "GlitchTip 7 runs everything in one process and refuses to start as a worker.";
              }
              {
                names = [
                  "GLITCHTIP_DOMAIN"
                  "APP_URL"
                ];
                reason = "The package sets GLITCHTIP_URL, which GlitchTip reads first.";
                fix = "Set env.GLITCHTIP_URL instead.";
              }
              {
                vars.ENABLE_USER_REGISTRATION = lib.boolToString config.registration;
                from = "the registration option";
                fix = "Remove it from env, and set registration.";
              }
              {
                vars.GLITCHTIP_ENABLE_UPTIME = lib.boolToString config.uptimeMonitoring;
                from = "the uptimeMonitoring option";
                fix = "Remove it from env, and set uptimeMonitoring.";
              }
              {
                vars.ENABLE_OBSERVABILITY_API = builtins.seq _metricsCheck (
                  lib.boolToString config.metrics.enabled
                );
                from = "the metrics.enabled option";
                fix = "Remove it from env, and set metrics.enabled.";
              }
              {
                vars = lib.optionalAttrs onBucket {
                  AWS_S3_ENDPOINT_URL = bucket.url;
                  AWS_STORAGE_BUCKET_NAME = bucket.bucket;
                  AWS_DEFAULT_REGION = bucket.region;
                  AWS_ACCESS_KEY_ID = bucket.credentials.out.keyRef "accessKeyId";
                  AWS_SECRET_ACCESS_KEY = bucket.credentials.out.keyRef "secretAccessKey";
                };
                names =
                  withFiles [
                    "AWS_S3_ENDPOINT_URL"
                    "AWS_STORAGE_BUCKET_NAME"
                    "AWS_ACCESS_KEY_ID"
                    "AWS_SECRET_ACCESS_KEY"
                  ]
                  ++ [
                    "DEFAULT_FILE_STORAGE"
                    "MEDIA_ROOT"
                  ];
                from = "the s3Bucket or storage dependency";
                fix = "Remove it from env. To keep files elsewhere, change deps.s3Bucket or deps.storage.";
              }
            ]
            # An empty value keeps the queue, the cache, and the sessions in
            # PostgreSQL. Without the variable, GlitchTip looks for a server
            # named "redis".
            ++ lib.optional ((config.env.VALKEY_URL or null) == null) {
              vars.VALKEY_URL = "";
              from = "the package, which keeps the queue in PostgreSQL";
              fix = "Remove it from env, or set it from a secret to use a Valkey.";
            }
            ++ lib.optional (relay != null) {
              vars = {
                EMAIL_HOST = relay.host;
                EMAIL_PORT = relay.port;
                EMAIL_USE_TLS = lib.boolToString (relay.tls == "starttls");
                EMAIL_USE_SSL = lib.boolToString (relay.tls == "implicit");
                DEFAULT_FROM_EMAIL = relay.from;
              }
              // lib.optionalAttrs (relayLogin != null) {
                EMAIL_HOST_USER = relayLogin.out.keyRef "username";
                EMAIL_HOST_PASSWORD = relayLogin.out.keyRef "password";
              };
              names = withFiles [
                "EMAIL_URL"
                "EMAIL_BACKEND"
                "EMAIL_HOST_USER"
                "EMAIL_HOST_PASSWORD"
              ];
              from = "the smtp dependency";
              fix = "Remove it from env. To use another mail server, change deps.smtp, and to change the sender, set mail.from.";
            };
          } config.env
        );

        container = {
          image = kix.image.ref config.image;
          inherit env;
          inherit (config) resources;
          securityContext = {
            allowPrivilegeEscalation = false;
            readOnlyRootFilesystem = true;
            capabilities.drop = [ "ALL" ];
          };
        }
        // lib.optionalAttrs (config.image.pullPolicy != null) {
          imagePullPolicy = config.image.pullPolicy;
        };

        # /_health/ answers without asking the database. /_health/full/ asks,
        # so an outage of PostgreSQL would restart every pod.
        healthProbe = {
          httpGet = {
            path = "/_health/";
            port = "http";
          };
          timeoutSeconds = 5;
        };

        # A server outside the cluster can have a private address, which the
        # `internet` rule leaves out. For one inside the cluster, Kix writes the
        # policy from the address in the pod's variables.
        databaseHost = builtins.unsafeDiscardStringContext pg.host;
        databasePort =
          if !kix.endpoints.isClusterHost clusterConfig.clusterDomain databaseHost then
            lib.toInt (builtins.unsafeDiscardStringContext (toString pg.port))
          else if builtins.hasContext pg.host || !kix.endpoints.egressEnforced scope then
            null
          else
            scope.fail {
              dependency = "database";
              message = "deps.database has the address ${pg.host}, a host inside the cluster that no Kix instance provides. This cluster blocks outgoing traffic that no network policy allows, and Kix cannot write a policy for a host it does not run.";
              fix = "Set deps.database to an instance that Kix runs, or give the kix.mkImport an address outside the cluster.";
            };
        bucketPort =
          if onBucket then
            s3.helpers.worldPort {
              inherit scope;
              inherit (clusterConfig) clusterDomain;
              dep = s3Bucket;
            }
          else
            null;
        outsidePorts = lib.unique (
          builtins.filter (port: port != null) [
            databasePort
            bucketPort
          ]
        );
        tcp = port: {
          inherit port;
          protocol = "TCP";
        };
        egressPolicy =
          suffix: rule:
          kix.operandPolicy {
            inherit scope;
            name = "${name}-${suffix}";
            operandOf = null;
            selector = self.deployment.out.selector;
            egress =
              (scope.networkPolicyEnforcer.netpol.translateIntentRules {
                intents.${suffix}.egress = [ rule ];
              }).egressRules;
          };
      in
      builtins.deepSeq
        [
          _filesCheck
          _credentialCheck
          _versionCheck
        ]
        {
          deployment =
            {
              inherit name;
              # Patch releases change the schema too.
              dataVersion = imageVersion;
            }
            // lib.optionalAttrs (!onBucket) {
              availability = {
                max = "none";
                reason = "Without deps.s3Bucket, GlitchTip keeps uploaded files on one PersistentVolumeClaim (`storage`), so it runs one pod.";
              };
            }
            // {
              spec = {
                replicas =
                  if onBucket then
                    kix.availability.pick availability {
                      none = 1;
                      pod = 2;
                      node = 2;
                      zone = 2;
                    }
                  else
                    1;
                # Old pods work on the new schema, so with a bucket they serve
                # until the new ones are ready. Two pods cannot share a claim.
                strategy.type = if onBucket then "RollingUpdate" else "Recreate";
                progressDeadlineSeconds = migrateSeconds + 60;
                selector.matchLabels = scope.selectorLabels;
                # GlitchTip reads these once at start. A Secret that Kix does
                # not build has no hash. The administrator's login has no
                # entry, because it only matters on an empty database.
                template.metadata.annotations = lib.filterAttrs (_: v: v != null) {
                  "checksum/database" = pg.credentials.out.contentHash or null;
                  "checksum/secret-key" = signingKey.out.contentHash or null;
                  "checksum/smtp" = if relayLogin == null then null else relayLogin.out.contentHash or null;
                  "checksum/s3" = if onBucket then bucket.credentials.out.contentHash or null else null;
                };
                template.spec = {
                  automountServiceAccountToken = false;
                  # A Service named valkey or database would otherwise set
                  # VALKEY_PORT or DATABASE_PORT.
                  enableServiceLinks = false;
                  # The preStop wait, the 60 seconds upstream's start script
                  # gives the server to finish its requests and tasks, and a
                  # reserve. A task that is cut off loses its events.
                  terminationGracePeriodSeconds = 75;
                  # The image's user.
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 5000;
                    runAsGroup = 5000;
                    fsGroup = 5000;
                    fsGroupChangePolicy = "OnRootMismatch";
                    seccompProfile.type = "RuntimeDefault";
                  };
                  initContainers = [
                    (
                      container
                      // {
                        name = "migrate";
                        command = [ "./bin/run-migrate.sh" ];
                      }
                      // lib.optionalAttrs (admin != null) {
                        env =
                          container.env
                          ++ admin.out.mkEnv {
                            INITIAL_USER_EMAIL = "email";
                            INITIAL_USER_PASSWORD = "password";
                          };
                      }
                    )
                  ];
                  containers = [
                    (
                      container
                      // {
                        name = "glitchtip";
                        ports = [ (kix.port "http" httpPort) ];
                        startupProbe = healthProbe // {
                          periodSeconds = 2;
                          failureThreshold = 60;
                        };
                        livenessProbe = healthProbe // {
                          periodSeconds = 10;
                          failureThreshold = 6;
                        };
                        readinessProbe = healthProbe // {
                          periodSeconds = 5;
                          failureThreshold = 3;
                        };
                        # Time for the route to stop sending requests here.
                        lifecycle.preStop.sleep.seconds = 5;
                      }
                    )
                  ];
                };
              };
            }
            |>
              kix.withMountsOn
                [
                  "migrate"
                  "glitchtip"
                ]
                [
                  # Uploads on their way to the store, and the symbolication
                  # cache of up to 1 GiB.
                  (kix.mount.emptyDir {
                    name = "tmp";
                    mountPath = "/tmp";
                    sizeLimit = "4Gi";
                  })
                ]
            |>
              kix.withMountsOn
                [ "glitchtip" ]
                [
                  (if onBucket then null else kix.mount.pvc storage { mountPath = "/code/uploads"; })
                ]
            |> scope.mkDeployment;

          service = self.deployment |> kix.service.fromWorkload { inherit name; } |> scope.mkResource;

          internetEgress = egressPolicy "internet-egress" {
            to = "internet";
            ports = [ (if config.uptimeMonitoring then tcp 1 // { endPort = 65535; } else tcp 443) ];
          };

          outsideEgress =
            if outsidePorts == [ ] then
              null
            else
              egressPolicy "outside-egress" {
                to = "world";
                ports = map tcp outsidePorts;
              };

          mailEgress = kix.contracts.smtp.helpers.egressPolicy {
            inherit scope;
            smtp = relay;
            name = "${name}-mail-egress";
            selector = self.deployment.out.selector;
          };

          root = {
            resource = self.service;
            out.version = kix.image.version config.image;
          };
        }
    )
    (
      # kix.expose reads all of these from `args`.
      {
        self,
        config,
        clusterConfig,
        scope,
        lib,
        gateway ? null,
        ingressNginx ? null,
        clusterIssuer ? null,
        ...
      }@args:
      let
        # GlitchTip answers below its base path and also without it.
        basePathName = if (config.env.BASE_PATH or null) != null then "BASE_PATH" else "FORCE_SCRIPT_NAME";
        basePathValue = config.env.${basePathName} or null;
        basePath =
          if basePathValue == null || basePathValue == "" then
            ""
          else if builtins.isString basePathValue && lib.hasPrefix "/" basePathValue then
            lib.removeSuffix "/" basePathValue
          else
            scope.fail {
              option = "env.${basePathName}";
              message = "metrics.enabled is true, and env.${basePathName} is not a string that starts with a slash, so Kix cannot keep /metrics below that path off the route.";
              fix = "Set env.${basePathName} to the path as a string, such as \"/glitchtip\".";
            };
      in
      kix.expose {
        service = "service";
        # GlitchTip limits the size of an event and of an upload itself.
        defaultAnnotations."nginx.ingress.kubernetes.io/proxy-body-size" = "0";
        # Redirects /metrics to the start page. An Ingress cannot do that, so
        # _metricsCheck refuses metrics on an instance with an Ingress, also
        # when it has an HTTPRoute as well. The rule is left out there, so that
        # the reader gets that error and not the one of kix.expose.
        extraRules = lib.optional (config.metrics.enabled && gateway != null && ingressNginx == null) {
          matches =
            map
              (value: {
                path = {
                  type = "Exact";
                  inherit value;
                };
              })
              (
                lib.unique [
                  "/metrics"
                  "${basePath}/metrics"
                ]
              );
          filters = [
            {
              type = "RequestRedirect";
              requestRedirect = {
                path = {
                  type = "ReplaceFullPath";
                  replaceFullPath = "/";
                };
                statusCode = 302;
              };
            }
          ];
        };
      } args
    )
    (kix.monitor {
      service = "service";
      port = "http";
      alerts.GlitchTipDown = {
        expr = kix.targetDownExpr {
          by = [
            "namespace"
            "job"
          ];
          selector = "namespace=\"${ns}\",job=\"${name}\"";
        };
        "for" = "10m";
        severity = "critical";
        summary = "GlitchTip is down.";
        description = "GlitchTip ${ns}/${name} has not answered Prometheus for 10 minutes. It is probably down, and applications lose the errors they report meanwhile. Check the pods of the Deployment ${name} in namespace ${ns}. After an upgrade, look at the log of the init container migrate first.";
      };
    })
  ];
}
