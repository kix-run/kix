# metabase: Metabase, a business intelligence and analytics tool, with its
# application database on PostgreSQL.
#
# Installs a Deployment and a Service on port 3000, and a route through
# `kix.expose` when the cluster has an ingress controller or a gateway and
# the instance has a host (`ingress.host`, or the cluster's `cluster.domain`).
# Metabase keeps all of its state in the application database, so the pods
# are stateless.
#
# Dependencies:
#   database (required)       a PostgreSQL database and role honouring the
#                             Postgres database contract
#                             (kix.contracts.postgresDatabase), such as
#                             stackgres-database. The package asks it for the
#                             citext extension, which Metabase's first
#                             migration creates. A database from
#                             `kix.mkImport` takes no configuration, so it
#                             must already have citext.
#   encryptionKey (required)  a secret with key `key`, at least 16
#                             characters, that encrypts the data-source
#                             credentials Metabase stores, and signs its
#                             sessions unless `env.MB_SESSION_SECRET_KEY`
#                             names another key. A `secret`, or a
#                             `secret-ref` for a Secret that ESO, Vault, or
#                             Infisical writes.
#   prometheus (optional)     adds the metrics port to the Service and a
#                             ServiceMonitor. The container serves metrics on
#                             port 9191 while `metrics.enabled` is true, with
#                             or without this dependency, so adding a
#                             Prometheus does not restart Metabase.
#
# Minimal instances, with a stackgres-cluster `postgres` elsewhere:
#
#   instances.analytics = {
#     metabase.package = packages.experimental.metabase;
#     metabase-db.package = packages.experimental.stackgres-database;
#     metabase-db-password = {
#       package = packages.secret;
#       aliases = [ "password" ];
#       config = { source = ./secrets/metabase-db.yaml; keys = [ "password" ]; };
#     };
#     metabase-encryption-key = {
#       package = packages.secret;
#       aliases = [ "encryptionKey" ];
#       config.source = ./secrets/metabase-key.sops.yaml;
#       config.keys = [ "key" ];   # a SOPS source must declare its keys
#     };
#   };
#
# The first person to open Metabase becomes its administrator. Create the administrator before
# you add the route: deploy with
# `partsOverlays = [ (_: _: _: { route = null; }) ];` on the instance, and open
# Metabase through `kubectl port-forward -n <namespace> svc/<instance> 3000`.
# Then remove the overlay.
#
# The encryption key cannot change after the first start without Metabase's
# `rotate-encryption-key` command: the stored data-source credentials would
# no longer decrypt.
#
# Give each instance its own database. Two instances on one application
# database both migrate its schema and encrypt with different keys, and
# nothing in the build refuses that wiring.
#
# The first start runs Metabase's schema migrations and can take longer than
# `kix deploy` waits for a Deployment. If the deploy reports a timeout, follow
# the rollout with `kubectl rollout status -n <namespace> deploy/<instance>`.
#
# Upgrades: a new version migrates the application database when it starts,
# and the Recreate strategy stops the old pods first. Upstream supports
# going from any version since 0.40 straight to the latest one. Metabase
# 0.65.5 started on the database that 0.63.19 left, with users, data
# sources, questions, and dashboards intact. Metabase 0.65.6 adds no
# migrations to 0.65.5. It started on the database 0.65.5 left and kept a
# saved question, and a plain deploy of 0.65.5 went back to it. Metabase
# 0.65.7 adds the change_log table. It started on the database 0.65.6 left
# and kept a saved question and a dashboard. Metabase 0.65.6 then started on
# the database 0.65.7 migrated and ran the saved questions, so going back to
# 0.65.6 needs no `migrate down`. Metabase 0.65.8 adds no migrations to
# 0.65.7. It started on the database 0.65.7 left and kept a saved question
# and a dashboard. A plain deploy of 0.65.7 then went back to it and ran the
# questions saved on both versions. Metabase 0.65.9 adds no migrations to
# 0.65.8. It started on the database 0.65.8 left and kept a saved question,
# a dashboard, and a PostgreSQL data source. A plain deploy of 0.65.8 then
# went back to it and ran the questions saved on both versions. Metabase
# 0.66.1 migrates the application database. One of its migrations copies
# each table's visibility into a new column and drops the old one. It
# started on the database 0.65.9 left and kept a PostgreSQL data source, a
# hidden table, saved questions, and a dashboard. Metabase 0.66.3 adds a
# column for the dimension lists that users edit on metrics. It started on
# the database 0.66.1 left and kept a PostgreSQL data source, a hidden
# table, saved questions, a dashboard, the SMTP settings, and a metric's
# edited dimensions. A plain deploy of 0.66.1 then went back to it and ran
# the questions saved on both versions, but the metric whose dimensions were
# edited on 0.66.3 showed its default dimensions. Metabase 0.66.4 rewrites
# three of the migrations of 0.66. It started on the database 0.66.3 left and
# kept a PostgreSQL data source, questions, a model, a metric, a dashboard,
# and an uploaded table. A plain deploy of 0.66.3 then went back to it and
# ran the questions saved on both versions. When 0.66.4 is the first 0.66
# release to migrate a database, 0.66.3 refuses that database ("3 changesets
# check sum"). To go back to 0.66.3 then, scale the Deployment to zero and
# clear the checksums in the application database, as the rollback of
# upstream's changeset rk5w2n does: `UPDATE databasechangelog SET md5sum =
# NULL WHERE id IN ('ge00l6', 'l3sz1n', 'ks9hno')`. Metabase 0.66.3 then
# started on such a database. Metabase 0.63.19 refuses a
# database that 0.65 migrated ("Downgrade detected") and never becomes
# ready. To go back to an older major version, scale the Deployment to
# zero, run the newer image once with the single argument `migrate down`
# (run_metabase.sh passes only its first argument to Java) and the same
# database variables, then deploy the older package version with
# `kix deploy --accept-migrations`. Metabase 0.63.19 then started and kept a question created on 0.65.5. After a
# `migrate down` with 0.66.1 or 0.66.3, 0.65.9 started, kept the hidden
# table hidden, and ran the questions saved on both versions. After a
# `migrate down` with 0.66.4, 0.65.9 started. Upstream
# recommends a backup of the application database before every upgrade,
# and restoring it is the other way back.
#
# `MB_SITE_URL` is the route's URL. When TLS terminates outside Kix (for
# example behind cloudflared), set `env.MB_SITE_URL` to the public URL.
#
# `MB_ANON_TRACKING_ENABLED` defaults to "false", so Metabase sends no
# anonymous usage statistics; set `env.MB_ANON_TRACKING_ENABLED = "true"` to
# send them.
#
# Replicas follow the cluster's availability level (one at `none`, two
# above); the instance's `availability` overrides it.
#
# Network policy covers the database and the route. The databases Metabase
# queries (its data sources) differ per instance, and the package declares
# no egress to them. Under default-deny, add a NetworkPolicy or a
# CiliumNetworkPolicy that selects this instance's pods and allows egress to
# its data sources.
#
# `out`: the Service's `name`, `fqdn`, and `port` (3000), and `version`, the
# Metabase version `image.tag` names.
#
# Escape hatches: `env` for Metabase settings, and the instance's
# `partsOverlays` for probes, strategy, replicas, and placement.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "0.66.4";
  name = scope.instanceName;

  # The first start creates Metabase's schema. A pod killed during a
  # migration can leave the application database corrupt, so the startup
  # probe and the progress deadline both allow 30 minutes.
  startupSeconds = 1800;

  httpPort = 3000;
  metricsPort = 9191;
in
{
  meta = {
    version = release;
    description = "Metabase, a business intelligence and analytics tool, with its application database on PostgreSQL";
    owner = "app-team";
  };

  # region:postgresDatabaseAssertions
  deps.database = {
    # Metabase's first migration runs CREATE EXTENSION citext.
    config.extensions = [ "citext" ];
    contract = kix.contracts.postgresDatabase;
  };
  # endregion:postgresDatabaseAssertions

  options = {
    image = kix.options.image {
      repository = "docker.io/metabase/metabase";
      tag = "v${release}";
      digest = "sha256:391b369d5deae3871893e5322dade8ec44d35e564beb0f7fd35ad11fa3590e65";
    };
    # A memory limit also sizes the heap (see JAVA_OPTS).
    resources = kix.options.resources {
      requests = {
        cpu = "250m";
        memory = "2Gi";
      };
      limits = {
        cpu = "2";
        memory = "4Gi";
      };
    };
    env = kix.options.env // {
      description = "Extra environment variables for Metabase settings the package does not set: a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. The database and encryptionKey dependencies are wired by the package. `JAVA_OPTS` replaces the heap setting and `MB_SITE_URL` the routed URL; null removes either. `MB_ANON_TRACKING_ENABLED` defaults to \"false\", and `MB_SESSION_SECRET_KEY` to the encryption key.";
    };
    ingress = kix.options.ingress;
    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        scope,
        kix,
        database,
        encryptionKey,
        prometheus ? null,
        ...
      }:
      let
        # Only `metrics.enabled` decides the metrics variable and container
        # port. Wiring a prometheus dependency changes the Service and the
        # ServiceMonitor but not the pod template, so it does not restart
        # the Recreate Deployment.
        metricsOn = config.metrics.enabled;
        scraped = metricsOn && prometheus != null;
        ek = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "encryptionKey";
          dep = encryptionKey;
          keys = [ "key" ];
        };
        # `kix.options.resources` drops null fields, so a removed limit is
        # absent here.
        hasMemoryLimit = (config.resources.limits or { }) ? memory;

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            defaults = {
              # Null when Kix cannot derive the URL, such as when nothing
              # routes to the instance; Metabase then records the URL of the
              # first administrator's request.
              MB_SITE_URL = self.exposure.urlOrNull;
              # The temurin JVM sizes its heap from the cgroup memory limit,
              # 25% by default. Half leaves room for metaspace, threads, and
              # off-heap buffers. run_metabase.sh puts a user's JAVA_OPTS
              # before its own flags, so env.JAVA_OPTS replaces only this.
              JAVA_OPTS = if hasMemoryLimit then "-XX:MaxRAMPercentage=50" else null;
              # Metabase sends anonymous usage statistics unless this is false.
              MB_ANON_TRACKING_ENABLED = "false";
              # Metabase signs its session keys with this one. It needs 16
              # characters or more, as the encryption key does.
              MB_SESSION_SECRET_KEY = ek.out.keyRef "key";
            };
            owned = [
              {
                vars = {
                  MB_DB_TYPE = "postgres";
                  MB_DB_HOST = database.out.host;
                  MB_DB_PORT = toString database.out.port;
                  MB_DB_DBNAME = database.out.database;
                  MB_DB_USER = database.out.credentials.out.keyRef "username";
                  MB_DB_PASS = database.out.credentials.out.keyRef "password";
                };
                # MB_DB_CONNECTION_URI, or the file MB_DB_CONNECTION_URI_FILE
                # names, replaces the host, port, and credentials above.
                # run_metabase.sh exits 1 when MB_DB_USER or MB_DB_PASS and
                # its _FILE variant are both set.
                names = [
                  "MB_DB_CONNECTION_URI"
                  "MB_DB_CONNECTION_URI_FILE"
                  "MB_DB_USER_FILE"
                  "MB_DB_PASS_FILE"
                ];
                from = "the database dependency";
                fix = "Wire a different database instance through deps.database instead.";
              }
              {
                vars.MB_ENCRYPTION_SECRET_KEY = ek.out.keyRef "key";
                from = "the encryptionKey dependency";
                fix = "Wire a different secret through deps.encryptionKey instead.";
              }
              {
                vars = {
                  MB_JETTY_HOST = "0.0.0.0";
                  MB_JETTY_PORT = toString httpPort;
                };
                from = "the package, so the Service and probes match the container";
              }
              {
                vars = lib.optionalAttrs metricsOn { MB_PROMETHEUS_SERVER_PORT = toString metricsPort; };
                names = lib.optional (!metricsOn) "MB_PROMETHEUS_SERVER_PORT";
                from = "the metrics.enabled option (port ${toString metricsPort}, matching the container port, the Service, and the ServiceMonitor)";
                fix =
                  if metricsOn then
                    "Remove it from env."
                  else
                    "Remove it from env, and set metrics.enabled = true to serve metrics.";
              }
            ];
          } config.env
        );

        httpProbe = path: {
          httpGet = {
            inherit path;
            port = "http";
          };
        };
      in
      {
        deployment =
          {
            inherit name;
            # Metabase compares the major version of its database with its
            # own, which is the second number of the tag, such as 66 in
            # v0.66.4.
            dataVersion = kix.image.minorVersion config.image;
            spec = {
              replicas = kix.availability.pick availability {
                none = 1;
                pod = 2;
                node = 2;
                zone = 2;
              };
              # Metabase migrates its schema on start, and pods of the old
              # version fail against the migrated schema. Pods of one version
              # may start together: Liquibase locks the application database.
              strategy.type = "Recreate";
              progressDeadlineSeconds = startupSeconds + 60;
              selector.matchLabels = scope.selectorLabels;
              # A changed database password or encryption key restarts the
              # pods, which read both once at start. A `secret-ref` has no
              # content hash; an External Secret rolls the pods through
              # reloader's `withReloadOn`.
              template.metadata.annotations = kix.checksums {
                database = database.out.credentials;
                encryption-key = ek;
              };
              template.spec = {
                automountServiceAccountToken = false;
                # Metabase reads every MB_* variable as a setting, and a
                # Service named mb-<x> would inject MB_<X>_SERVICE_HOST and
                # MB_<X>_PORT.
                enableServiceLinks = false;
                # Kubernetes default: Metabase documents no shutdown drain.
                terminationGracePeriodSeconds = 30;
                containers = [
                  {
                    name = "metabase";
                    image = kix.image.ref config.image;
                    imagePullPolicy = config.image.pullPolicy;
                    inherit env;
                    ports = [
                      (kix.port "http" httpPort)
                    ]
                    ++ lib.optional metricsOn (kix.port "metrics" metricsPort);
                    # /api/health answers 503 until the migrations finish.
                    startupProbe = httpProbe "/api/health" // {
                      periodSeconds = 10;
                      timeoutSeconds = 5;
                      failureThreshold = startupSeconds / 10;
                    };
                    # /livez does not check the database, so an outage of the
                    # application database does not restart every pod into a
                    # fresh start.
                    livenessProbe = httpProbe "/livez" // {
                      periodSeconds = 10;
                      timeoutSeconds = 5;
                      failureThreshold = 6;
                    };
                    # /readyz answers 503 while the application database is
                    # unreachable, so the pods leave the Service.
                    readinessProbe = httpProbe "/readyz" // {
                      periodSeconds = 5;
                      timeoutSeconds = 3;
                      failureThreshold = 3;
                    };
                    resources = config.resources;
                    # run_metabase.sh starts Java directly when it is already
                    # non-root. 2000 is the uid run_metabase.sh gives its
                    # `metabase` user when the container starts as root.
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = 2000;
                      runAsGroup = 2000;
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                  }
                ];
              };
            };
          }
          |> kix.withMounts [
            # Metabase's plugins directory, `plugins` under the image's
            # working directory `/`, for drivers that metabase.jar does not
            # bundle.
            (kix.mount.emptyDir {
              name = "plugins";
              mountPath = "/plugins";
              sizeLimit = "512Mi";
            })
            # java.io.tmpdir, for JVM and Jetty temporary files. The kubelet
            # evicts the pod when a volume exceeds its sizeLimit.
            (kix.mount.emptyDir {
              name = "tmp";
              mountPath = "/tmp";
              sizeLimit = "2Gi";
            })
          ]
          |> scope.mkDeployment;

        # The metrics port joins the Service only when something scrapes it.
        service =
          self.deployment
          |> kix.service.fromWorkload {
            inherit name;
            ports = [
              {
                name = "http";
                port = httpPort;
                targetPort = "http";
              }
            ]
            ++ lib.optional scraped {
              name = "metrics";
              port = metricsPort;
              targetPort = "metrics";
            };
          }
          |> scope.mkResource;

        root = {
          resource = self.service;
          out.version = kix.image.version config.image;
        };
      }
    )
    (kix.expose {
      service = "service";
      # A question can run longer than Envoy's default of 15 seconds.
      timeouts.request = "0s";
    })
    (kix.monitor { service = "service"; })
  ];
}
