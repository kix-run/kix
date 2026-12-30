# betterdb: BetterDB Monitor, a monitoring and observability tool for
# Valkey and Redis, watching the Valkey its `redis` dependency names.
#
# Installs a Deployment and a Service on port 3001 that serves the web UI,
# the API under /api, and Prometheus metrics at /api/prometheus/metrics. It
# runs the free Community tier on the `-no-ai` image and needs no license.
#
# Dependencies:
#   redis (required)          the Valkey to monitor, honouring
#                             kix.contracts.redis: a `valkey` in this
#                             namespace (it reads its password Secret), or a
#                             `kix.mkImport` whose `out.credentials` names
#                             the password secret. Against a valkey that
#                             publishes `out.sentinel`, BetterDB connects to
#                             the Sentinel port and registers the primary and
#                             each replica as its own connection
#                             (SENTINEL_AUTO_REGISTER_NODES), with the
#                             valkey's password, which it also sends to the
#                             data nodes for the per-node reads of anomaly
#                             detection, a licensed feature
#                             (DB_NODE_PASSWORD). With `out.tls`, BetterDB
#                             connects over TLS and verifies the server's
#                             certificate against Node.js's built-in CA
#                             list.
#   authSecret (required)     a `secret` or `secret-ref` with key `secret`,
#                             at least 32 characters (AUTH_SECRET). It signs
#                             sessions and agent tokens (the package refuses
#                             SESSION_SECRET, which would replace it for
#                             agent tokens), so sessions survive a restart. Generate it once with
#                             `openssl rand -hex 32`.
#   encryptionKey (required)  a `secret` or `secret-ref` with key `key`, at
#                             least 16 characters (ENCRYPTION_KEY). BetterDB
#                             encrypts the passwords of connections added in
#                             the UI with it; without the same key it cannot
#                             read them back.
#   database (required with storageType = "postgres", the default)
#                             a PostgreSQL database honouring
#                             kix.contracts.postgresDatabase, such as a
#                             `stackgres-database`, for users, connections,
#                             and metric history. Give each instance its
#                             own: two on one database share one user list.
#                             With storageType = "memory" BetterDB keeps
#                             everything in memory, the package takes no
#                             database, and it warns (`memoryStorage`).
#   bootstrapAdmin (optional) a `secret` or `secret-ref` with keys `email`
#                             and `password` (8 to 128 characters). BetterDB
#                             creates the workspace owner from it at start,
#                             before it listens, when it has no users yet,
#                             so sign-up is closed from the first request.
#                             See "The workspace owner" below.
#   prometheus (optional)     a ServiceMonitor and the alerts below when
#                             `metrics.enabled` is true.
#   ingressNginx or gateway (optional)
#                             a route from `kix.expose`, only when
#                             `ingress.host` is set. AUTH_PUBLIC_URL follows
#                             the route, with its scheme: BetterDB marks
#                             session cookies Secure only for an https URL.
#
# Minimal instances, with SOPS files that hold the secret values and a
# stackgres-cluster `postgres` elsewhere:
#
#   instances.monitoring = {
#     betterdb.package = packages.experimental.betterdb;
#     betterdb-db.package = packages.experimental.stackgres-database;
#     betterdb-db-password = {
#       package = packages.secret;
#       aliases = [ "password" ];
#       config = { source = ./secrets/betterdb-db.yaml; keys = [ "password" ]; };
#     };
#     valkey.package = packages.valkey;
#     valkey-password = {
#       package = packages.secret;
#       aliases = [ "valkeyPassword" ];
#       config = { source = ./secrets/valkey-password.yaml; keys = [ "password" ]; };
#     };
#     betterdb-auth-secret = {
#       package = packages.secret;
#       aliases = [ "authSecret" ];
#       config = { source = ./secrets/betterdb-auth.yaml; keys = [ "secret" ]; };
#     };
#     betterdb-encryption-key = {
#       package = packages.secret;
#       aliases = [ "encryptionKey" ];
#       config = { source = ./secrets/betterdb-key.yaml; keys = [ "key" ]; };
#     };
#     betterdb-admin = {
#       package = packages.secret;
#       aliases = [ "bootstrapAdmin" ];
#       config = { source = ./secrets/betterdb-admin.yaml; keys = [ "email" "password" ]; };
#     };
#   };
#
# clusters/test-betterdb.nix evaluates the same instances, with SOPS files
# for the database password and bootstrapAdmin in one namespace and
# `stringData` secrets for the rest.
#
# The workspace owner: with `bootstrapAdmin`, the package mounts its two
# keys read-only at /run/secrets/betterdb-bootstrap and sets
# AUTH_BOOTSTRAP_EMAIL_FILE and AUTH_BOOTSTRAP_PASSWORD_FILE. BetterDB
# creates the owner only when it has no users, so on PostgreSQL changing the
# secret later changes no password, and the pod carries no checksum of it
# (with storageType = "memory" the next start uses the new values). When
# BetterDB creates the owner, a password outside 8 to 128 characters or an
# invalid email stops it at start.
# The package refuses the other AUTH_BOOTSTRAP_* variables in `env`, so the
# password cannot land in the rendered Deployment. `env.AUTH_BOOTSTRAP_NAME`
# sets the owner's display name (default: the part of the email before @).
# With `bootstrapAdmin`, the package also refuses WORKSPACE_DISABLED, with
# which BetterDB does not start.
#
# Without `bootstrapAdmin`, the first person to register in the UI becomes
# its owner. The package then routes the UI only when the instance sets
# `ingress.host` (`kix.expose` with `deriveHost = false`) and warns
# (`openRegistration`) while it does: register the owner through
# `kubectl port-forward` before setting `ingress.host`. With
# storageType = "memory" every restart empties the user list, so without
# `bootstrapAdmin` the package refuses `ingress.host` with it; with it, each
# start creates the owner again. The package also refuses
# WORKSPACE_DISABLED while routed, which turns sign-in off, and CLOUD_MODE,
# which is for BetterDB's hosted service.
#
# Outbound calls and open endpoints: the package sets
# BETTERDB_TELEMETRY = "false" (no usage telemetry), CVE_ENABLED = "false"
# (no vulnerability feeds from GitHub, NVD, CISA, FIRST, and MITRE),
# AUTH_BROKER_DISABLED = "true" (no sign-in through betterdb.com, which
# BetterDB offers once AUTH_PUBLIC_URL is set), and
# OTEL_INGEST_ENABLED = "false" (BetterDB's OTLP endpoints, /v1/traces and
# /v1/external/metrics, take writes without a login and check a token only
# when OTEL_INGEST_TOKEN is set). Set any of them in `env` to turn it back
# on. /ingest/ forwards browser requests to PostHog without a login; the
# package opens no egress for it.
#
# With `ingress.host` set, the package sets TRUST_PROXY, so BetterDB
# rate-limits sign-in by the client address the ingress controller forwards
# rather than by the controller's own address: "true" behind ingress-nginx,
# and behind a Gateway the private address ranges, so that BetterDB takes the
# visitor's address from the end of X-Forwarded-For. With a CDN in front of
# the Gateway, set `env.TRUST_PROXY` to these ranges and the CDN's. The
# derived network policy admits only the ingress controller and Prometheus to
# the pod. On a cluster with no network policy enforcer, another pod could
# reach BetterDB directly and forge that address to escape the rate limit; set
# `env.TRUST_PROXY` to the controller's addresses there.
#
# BetterDB keeps its history for ever by default, so the database grows until
# its volume is full. `env.LOCAL_RETENTION_DAYS` sets a limit on a new
# instance. On one that has run before, set it in the UI under Settings, Data
# Retention, which deletes the older history.
#
# BetterDB runs one replica. Its pollers, anomaly baselines, and MONITOR
# capture sessions live in each process, with no leader election, so a
# second pod polls the same Valkey again and keeps its own history
# (charts/betterdb-monitor/values.yaml upstream says to keep one replica).
# The Recreate strategy stops the old pod before the new one starts, because
# a new version migrates its PostgreSQL schema on start.
#
# A license is optional. Pass it through `env` as a secretKeyRef:
# BETTERDB_LICENSE_KEY for an online key, which needs an egress policy the
# package does not write, or BETTERDB_OFFLINE_LICENSE for a signed offline
# token, which BetterDB checks with no network access. A license activated
# in the UI is kept in BETTERDB_DATA_DIR, an emptyDir, so it is lost when
# the pod restarts. That directory also holds the instance id and migration
# verdicts. The auth secret it would also hold comes from `authSecret`.
#
# Metrics are served on the UI's port. When `ingress.host` routes the UI,
# /api/prometheus/metrics is public too, because the ServiceMonitor scrapes
# without a token. BetterDB checks a bearer token only when
# PROMETHEUS_METRICS_TOKEN is set, and `kix.monitor` sends none, so the
# package refuses that variable while a prometheus provider scrapes.
#
# BetterDB reads its secrets once at start. A changed `secret` restarts the
# pod through a checksum annotation, except bootstrapAdmin (see "The
# workspace owner"); a `secret-ref` has no content hash, so rotating one
# needs a manual restart.
#
# BetterDB saves the Valkey from its environment at start when it has no
# saved connection (always with storageType = "memory"). A Valkey that is
# unreachable then is saved anyway, and BetterDB's health checks reconnect
# it every 10 seconds. A Valkey that refuses the password at that first
# start is not saved: fix the password and restart the pod
# (connection-registry.service.ts upstream).
#
# Alerts, with `metrics.enabled` and a prometheus provider:
#   BetterDBDown              no BetterDB target is up for 5 minutes.
#   BetterDBPollStale         a monitored connection has had no successful
#                             poll for 5 minutes (betterdb_poll_stale).
#   BetterDBNeverPolled       BetterDB is up but has not polled any
#                             connection for 10 minutes: the Valkey has been
#                             unreachable since BetterDB started, or refused
#                             its password.
# The Valkey's own health (memory, replication, and rejected connections) is
# the valkey package's alerts; BetterDB's anomaly and incident metrics are
# dashboard material.
#
# Network policy covers the Valkey (and, with Sentinel, its data nodes, which
# share the valkey Service's pods), the database, and the route. Connections
# added in the UI to other servers and webhooks are not opened; add a
# NetworkPolicy or a CiliumNetworkPolicy for the pods when the instance
# needs them.
#
# Memory limits: a Valkey in a container reports the RAM of its node, so
# BetterDB's fork memory check, part of licensed anomaly detection, compares
# against that, and the dashboard advises setting a limit. Set
# `env.DB_MEMORY_LIMIT_BYTES` to the Valkey container's memory limit in bytes;
# with Sentinel it covers every data node too. For a connection added in the
# UI, set the limit under Manage connections. The upstream chart lets BetterDB
# list pods to find the limits itself. This package gives the pod no Kubernetes
# API access, because the pod can serve a public UI, so that lookup is off.
#
# Upgrades: BetterDB migrates its PostgreSQL schema when it starts. On
# kind, 0.60.0 started on the database 0.59.0 left and kept its users, and a
# plain deploy of 0.59.0 then went back to it the same way; 0.62.0 started
# on the database 0.60.0 left and kept its users. 0.63.0 adds two empty
# columns (webhooks.routing_key and connections.memory_limit_bytes). On kind,
# it started on the database 0.62.0 left, 0.62.0 then started on it again,
# and each kept the connections and webhooks the other had saved. 0.62.0 does
# not know the PagerDuty, Microsoft Teams, and Google Chat formats and sends
# such a webhook in the generic format, so disable those webhooks before
# going back.
#
# `out`: the Service's `name`, `fqdn`, and `port` (3001), and `version`, the
# BetterDB version `image.tag` names.
#
# Escape hatches: `env` for BetterDB settings, and the instance's
# `partsOverlays` for probes, placement, and the pod spec.
#
# Limits: one replica (`meta.availability.max`); a restart drops MONITOR
# captures and anomaly baselines, and with storageType = "memory" every
# user, connection, and metric. A Valkey that refuses the password at start
# leaves BetterDB without its connection until a restart (above). With a database
# whose `out.tls` is true (stackgres-database), BetterDB connects over TLS
# without verifying the server's certificate (STORAGE_SSL_NO_VERIFY). To
# verify it, mount a CA file through `partsOverlays` and set
# `env.STORAGE_SSL_CA` to its path; an HTTPS CA URL needs egress the
# package does not open. A Valkey with TLS
# signed by a private CA is not supported (DB_TLS_CA_FILE is not wired).

{
  scope,
  lib,
  kix,
}:

let
  release = "0.63.0";
  name = scope.instanceName;

  httpPort = 3001;
  metricsPath = "/api/prometheus/metrics";
  dataDir = "/app/data";
  bootstrapDir = "/run/secrets/betterdb-bootstrap";

  # The upstream chart gives the first start, which creates the PostgreSQL
  # schema, 10 minutes (charts/betterdb-monitor/values.yaml startupProbe).
  startupSeconds = 600;

  # Variables env.schema.ts reads as credentials. A string value would land
  # in Kix's local store and the rendered Deployment.
  credentialNames = [
    "PROMETHEUS_METRICS_TOKEN"
    "PROMETHEUS_METRICS_PUBLIC_TOKEN"
    "OTEL_INGEST_TOKEN"
    "CVE_GITHUB_TOKEN"
    "POSTHOG_API_KEY"
    "STORAGE_AUTH_TOKEN"
    "BETTERDB_LICENSE_KEY"
    "BETTERDB_OFFLINE_LICENSE"
    # Read by the bundled OpenTelemetry OTLP exporters; they carry
    # Authorization headers.
    "OTEL_EXPORTER_OTLP_HEADERS"
    "OTEL_EXPORTER_OTLP_METRICS_HEADERS"
    "OTEL_EXPORTER_OTLP_LOGS_HEADERS"
  ];
in
{
  meta = {
    name = "betterdb";
    version = release;
    description = "BetterDB Monitor, a monitoring and observability tool for Valkey and Redis";
    owner = "platform";
    availability = {
      max = "none";
      reason = "BetterDB runs its pollers, anomaly baselines, and MONITOR captures in each pod without leader election, so a second replica would poll the same server again and keep separate history.";
    };
    warnings = {
      memoryStorage.description = "`storageType` is \"memory\", so BetterDB keeps users, connections, and metric history in memory and loses them on every restart";
      openRegistration.description = "`ingress.host` routes the UI without `bootstrapAdmin`, so the first visitor to register becomes the workspace owner";
    };
  };

  deps.database.contract = kix.contracts.postgresDatabase;

  deps.redis.contract = kix.contracts.redis;

  warnings =
    { config, deps, ... }:
    let
      seeded = (deps.bootstrapAdmin or null) != null;
    in
    lib.optional (config.storageType == "memory") {
      rule = "memoryStorage";
      option = "storageType";
      message =
        if seeded then
          "storageType is \"memory\": every restart erases BetterDB's users, connections, and metric history; only the bootstrapAdmin owner is created again."
        else
          "storageType is \"memory\": every restart erases BetterDB's users, connections, and metric history, and the next visitor can register as the owner.";
      fix = "Set storageType = \"postgres\" and add a PostgreSQL database (such as a stackgres-database instance) in this namespace, or connect one with deps.database.";
    }
    ++ lib.optional (config.ingress.host != null && !seeded) {
      rule = "openRegistration";
      option = "ingress.host";
      message = "ingress.host routes the UI, and no bootstrapAdmin creates the owner: if no one has registered yet, the first visitor to register through the route becomes the workspace owner.";
      fix = "Wire a secret with keys email and password through deps.bootstrapAdmin. If the owner already registered through kubectl port-forward, accept this warning in scorecard.exceptions.";
    };

  options = {
    image = kix.options.image {
      repository = "docker.io/betterdb/monitor";
      tag = "${release}-no-ai";
      digest = "sha256:6756296318e0fb703f39d6e76d247f59d99142e23ee9f27cd5549e2a86673c29";
      description = "The BetterDB Monitor image. The `-no-ai` variant has no AI assistant and no local model.";
    };
    # The upstream chart's defaults (charts/betterdb-monitor/values.yaml).
    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "256Mi";
      };
      limits = {
        cpu = "1";
        memory = "1Gi";
      };
    };
    env = kix.options.env // {
      description = "Extra environment variables for BetterDB settings. Each value can be a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. Credential variables such as `BETTERDB_LICENSE_KEY` require a `secretKeyRef`. The package sets the Valkey, database, and secret variables from dependencies. Defaults: `BETTERDB_TELEMETRY`, `CVE_ENABLED`, and `OTEL_INGEST_ENABLED` are `\"false\"`, `AUTH_BROKER_DISABLED` is `\"true\"`, and `AUTH_PUBLIC_URL` matches the route URL.";
    };
    storageType = lib.mkOption {
      type = lib.types.enum [
        "postgres"
        "memory"
      ];
      default = "postgres";
      description = "Where BetterDB stores users, connections, and metric history. `\"postgres\"` uses the `database` dependency (required when selected). `\"memory\"` requires no database, but loses all data on every restart. The `-no-ai` image does not include SQLite.";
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
        redis,
        authSecret,
        encryptionKey,
        bootstrapAdmin ? null,
        database ? null,
        prometheus ? null,
        ...
      }:
      let
        auth = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "authSecret";
          dep = authSecret;
          keys = [ "secret" ];
        };
        ek = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "encryptionKey";
          dep = encryptionKey;
          keys = [ "key" ];
        };
        # Null when the instance has no bootstrapAdmin.
        admin = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "bootstrapAdmin";
          dep = bootstrapAdmin;
          keys = [
            "email"
            "password"
          ];
        };
        seeded = admin != null;

        # Only `storageType` decides whether the database is read, so a
        # `database` that happens to be in the namespace is not picked up.
        postgres = config.storageType == "postgres";
        routed = config.ingress.host != null;
        # The ServiceMonitor sends no token, so a token would fail every
        # scrape. Only the env check reads `prometheus`, so the pod template
        # does not change when a provider appears.
        scraped = config.metrics.enabled && prometheus != null;
        storageCheck =
          if !postgres && routed && !seeded then
            scope.fail {
              option = "ingress.host";
              message = "ingress.host cannot route the UI when storageType is \"memory\" and no bootstrapAdmin creates the owner: every restart erases BetterDB's user list, and the next visitor could register as the owner.";
              fix = "Wire a secret with keys email and password through deps.bootstrapAdmin, set storageType = \"postgres\" and connect a database, or remove ingress.host and open the UI with kubectl port-forward.";
            }
          else if postgres && database == null then
            scope.fail {
              dependency = "database";
              message = "storageType is \"postgres\", but no database dependency was found.";
              fix = "Add a PostgreSQL database (such as a stackgres-database instance) in this namespace, connect one with deps.database, or set storageType = \"memory\" to keep data in memory.";
            }
          else
            null;

        sentinel = kix.contracts.redis.helpers.usesSentinel redis;
        valkeyAuth = redis.out ? credentials;

        literalCredentials = builtins.filter (
          n: builtins.isString (config.env.${n} or null)
        ) credentialNames;
        credentialCheck =
          if literalCredentials != [ ] then
            scope.fail {
              option = "env";
              message = "env sets ${lib.concatStringsSep ", " literalCredentials} to a plain string, which would expose credentials in Kix's local store and the rendered Deployment.";
              fix = "Set each variable to a secretKeyRef referencing a Secret managed outside Kix (with kix.untrackedRef).";
            }
          else
            null;

        # node-postgres reads the login from PGUSER and PGPASSWORD when
        # STORAGE_URL carries none, so the password needs no URL escaping.
        databaseEnv = lib.optionals postgres (
          database.out.credentials.out.mkEnv {
            PGUSER = "username";
            PGPASSWORD = "password";
          }
        );

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            defaults = {
              BETTERDB_TELEMETRY = "false";
              CVE_ENABLED = "false";
              AUTH_BROKER_DISABLED = "true";
              OTEL_INGEST_ENABLED = "false";
              # Null when nothing routes to the instance; BetterDB then
              # leaves session cookies without the Secure flag.
              AUTH_PUBLIC_URL = self.exposure.urlOrNull;
              # Behind the route every request comes from the ingress
              # controller, so without this all users share one sign-in
              # rate-limit bucket. The derived policy admits only the
              # controller and Prometheus to the pod, which is the case
              # config/trust-proxy.ts upstream names for "true". A Gateway's
              # proxies add the visitor's address to the X-Forwarded-For they
              # receive, so there BetterDB takes the last one that is not
              # private.
              TRUST_PROXY =
                if !routed then
                  null
                else if self.exposure.writesHTTPRoute then
                  "loopback,linklocal,uniquelocal"
                else
                  "true";
            };
            owned = [
              {
                vars = {
                  # Against Sentinel, DB_PORT is the Sentinel port: BetterDB
                  # sees a Sentinel there and registers the data nodes it
                  # monitors, which the valkey Service's port alone would
                  # not tell apart.
                  DB_HOST = redis.out.host;
                  DB_PORT = if sentinel then redis.out.sentinel.port else redis.out.port;
                  DB_TLS = if redis.out.tls or false then "true" else "false";
                }
                // lib.optionalAttrs sentinel { SENTINEL_AUTO_REGISTER_NODES = "true"; }
                // lib.optionalAttrs valkeyAuth { DB_PASSWORD = redis.out.credentials.out.keyRef "password"; }
                # The data nodes behind the Sentinel take the same password
                # (an empty one when the Valkey has none). The per-node reads
                # of anomaly detection (licensed) use DB_NODE_* and never
                # DB_PASSWORD, so without this they stay off.
                // lib.optionalAttrs sentinel {
                  DB_NODE_PASSWORD = if valkeyAuth then redis.out.credentials.out.keyRef "password" else "";
                };
                # DB_USERNAME, DB_AUTH_MODE, and the TLS files change how
                # BetterDB uses the password and TLS setting above; the
                # contract names no user and no CA.
                names =
                  lib.optional (!valkeyAuth) "DB_PASSWORD"
                  ++ lib.optional (!sentinel) "DB_NODE_PASSWORD"
                  ++ [
                    "DB_USERNAME"
                    "DB_NODE_USERNAME"
                    "DB_AUTH_MODE"
                    "DB_TLS_CA_FILE"
                    "DB_TLS_CERT_FILE"
                    "DB_TLS_KEY_FILE"
                    "DB_TLS_KEY_PASSPHRASE"
                  ]
                  ++ lib.optional (!sentinel) "SENTINEL_AUTO_REGISTER_NODES";
                from = "the redis dependency";
                fix = "Connect a different Valkey or Redis server with deps.redis instead.";
              }
              (
                if postgres then
                  {
                    vars = {
                      STORAGE_TYPE = "postgres";
                      STORAGE_URL = "postgresql://${database.out.host}:${toString database.out.port}/${database.out.database}";
                    }
                    # The contract names no CA, and node-postgres treats
                    # sslmode=require as verify-full. BetterDB turns this
                    # into sslmode=no-verify (postgres.adapter.ts upstream):
                    # TLS without checking the server's certificate.
                    // lib.optionalAttrs ((database.out.tls or null) == true) { STORAGE_SSL_NO_VERIFY = "true"; };
                    names = [
                      "PGUSER"
                      "PGPASSWORD"
                      "PGPASSFILE"
                      "STORAGE_AUTH_TOKEN"
                      "STORAGE_SQLITE_FILEPATH"
                    ];
                    from = "the database dependency";
                    fix = "Connect a different database with deps.database instead.";
                  }
                else
                  {
                    vars.STORAGE_TYPE = "memory";
                    names = [
                      "STORAGE_URL"
                      "STORAGE_AUTH_TOKEN"
                      "STORAGE_SQLITE_FILEPATH"
                    ];
                    from = "storageType = \"memory\"";
                    fix = "Set storageType = \"postgres\" and connect a database instead.";
                  }
              )
              {
                vars.AUTH_SECRET = auth.out.keyRef "secret";
                # SESSION_SECRET replaces AUTH_SECRET for agent tokens
                # (self-hosted-agent.module.ts upstream).
                names = [ "SESSION_SECRET" ];
                from = "the authSecret dependency";
                fix = "Connect a different secret with deps.authSecret instead.";
              }
              {
                vars.ENCRYPTION_KEY = ek.out.keyRef "key";
                from = "the encryptionKey dependency";
                fix = "Connect a different secret with deps.encryptionKey instead.";
              }
              # BetterDB refuses a variable and its _FILE together, and a
              # plain value would put the password in the Deployment.
              (
                if seeded then
                  {
                    vars = {
                      AUTH_BOOTSTRAP_EMAIL_FILE = "${bootstrapDir}/email";
                      AUTH_BOOTSTRAP_PASSWORD_FILE = "${bootstrapDir}/password";
                    };
                    names = [
                      "AUTH_BOOTSTRAP_EMAIL"
                      "AUTH_BOOTSTRAP_PASSWORD"
                    ];
                    from = "the bootstrapAdmin dependency";
                    fix = "Remove them from env, and change the owner's email or password in the bootstrapAdmin secret.";
                  }
                else
                  {
                    names = [
                      "AUTH_BOOTSTRAP_EMAIL"
                      "AUTH_BOOTSTRAP_PASSWORD"
                      "AUTH_BOOTSTRAP_EMAIL_FILE"
                      "AUTH_BOOTSTRAP_PASSWORD_FILE"
                    ];
                    reason = "the owner's email and password come only from deps.bootstrapAdmin, which takes a secret or a secret-ref";
                    fix = "Remove them from env, and wire a secret with keys email and password through deps.bootstrapAdmin.";
                  }
              )
              {
                names = lib.optional (!seeded) "AUTH_BOOTSTRAP_NAME";
                reason = "it names the owner that deps.bootstrapAdmin creates, this instance has no bootstrapAdmin, and BetterDB does not start with a name and no email";
                fix = "Wire a secret with keys email and password through deps.bootstrapAdmin, or remove AUTH_BOOTSTRAP_NAME from env.";
              }
              {
                vars = {
                  PORT = toString httpPort;
                  NODE_ENV = "production";
                  BETTERDB_DATA_DIR = dataDir;
                  PROMETHEUS_METRICS_ENABLED = if config.metrics.enabled then "true" else "false";
                };
                from = "the package, so the Service, probes, data volume, and ServiceMonitor match the container";
              }
              {
                names = [ "CLOUD_MODE" ];
                reason = "it switches BetterDB to its hosted-service authentication";
              }
              (
                if routed then
                  {
                    names = [ "WORKSPACE_DISABLED" ];
                    reason = "ingress.host routes the UI publicly, and WORKSPACE_DISABLED disables sign-in";
                    fix = "Remove WORKSPACE_DISABLED from env, or remove ingress.host.";
                  }
                else
                  {
                    names = lib.optional seeded "WORKSPACE_DISABLED";
                    reason = "it turns off users, and BetterDB does not start with WORKSPACE_DISABLED and a bootstrapAdmin owner";
                    fix = "Remove WORKSPACE_DISABLED from env, or remove deps.bootstrapAdmin.";
                  }
              )
              {
                names = lib.optional scraped "PROMETHEUS_METRICS_TOKEN";
                reason = "the ServiceMonitor scrapes without a token, so BetterDB would reject every scrape";
                fix = "Remove PROMETHEUS_METRICS_TOKEN from env, or set metrics.enabled = false.";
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
      builtins.deepSeq
        [
          storageCheck
          credentialCheck
        ]
        {
          deployment =
            {
              inherit name;
              spec = {
                replicas = 1;
                strategy.type = "Recreate";
                progressDeadlineSeconds = startupSeconds + 60;
                selector.matchLabels = scope.selectorLabels;
                # BetterDB reads its secrets once at start. The
                # bootstrapAdmin secret has no checksum: BetterDB uses it only
                # while it has no users, so on PostgreSQL a change would
                # restart the pod for nothing, and with storageType =
                # "memory" the restart would erase every user, connection,
                # and metric to change the owner's password.
                template.metadata.annotations = kix.checksums {
                  auth-secret = auth;
                  encryption-key = ek;
                  valkey-password = if valkeyAuth then redis.out.credentials else null;
                  database = if postgres then database.out.credentials else null;
                };
                template.spec = {
                  automountServiceAccountToken = false;
                  # BetterDB reads DB_*, PORT, and many other short names; a
                  # Service named `db` would inject DB_PORT.
                  enableServiceLinks = false;
                  # Kubernetes default. BetterDB waits up to 8 seconds for a
                  # running action when it stops (docs/actions.md upstream).
                  terminationGracePeriodSeconds = 30;
                  # The image's `betterdb` user (Dockerfile upstream).
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 1001;
                    runAsGroup = 1001;
                    fsGroup = 1001;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    {
                      name = "betterdb";
                      image = kix.image.ref config.image;
                      imagePullPolicy = config.image.pullPolicy;
                      env = databaseEnv ++ env;
                      ports = [ (kix.port "http" httpPort) ];
                      # /api/health/live answers once the server listens and
                      # never dials the Valkey, so a Valkey outage leaves the
                      # UI up and the pod running (health.controller.ts
                      # upstream).
                      startupProbe = httpProbe "/api/health/live" // {
                        periodSeconds = 5;
                        timeoutSeconds = 3;
                        failureThreshold = startupSeconds / 5;
                      };
                      livenessProbe = httpProbe "/api/health/live" // {
                        periodSeconds = 15;
                        timeoutSeconds = 3;
                        failureThreshold = 3;
                      };
                      readinessProbe = httpProbe "/api/health/live" // {
                        periodSeconds = 10;
                        timeoutSeconds = 3;
                        failureThreshold = 3;
                      };
                      resources = config.resources;
                      securityContext = {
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
              (kix.mount.emptyDir {
                name = "data";
                mountPath = dataDir;
                sizeLimit = "64Mi";
              })
              # Readable by owner and group only (0440); fsGroup gives the
              # files the image's group, 1001.
              (kix.mount.secret admin {
                name = "bootstrap-admin";
                mountPath = bootstrapDir;
                readOnly = true;
                items =
                  map
                    (key: {
                      inherit key;
                      path = key;
                    })
                    [
                      "email"
                      "password"
                    ];
                defaultMode = 288;
              })
            ]
            |> scope.mkDeployment;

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
              ];
            }
            |> scope.mkResource;

          root = {
            resource = self.service;
            out.version = kix.image.version config.image;
          };
        }
    )

    # The route exists only when `ingress.host` is set: without
    # bootstrapAdmin the first visitor can register as the owner.
    (kix.expose {
      service = "service";
      deriveHost = false;
    })

    (
      {
        self,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      kix.monitor {
        service = "service";
        port = "http";
        path = metricsPath;
        alerts =
          let
            sel = ''namespace="${scope.namespaceName}", service="${self.service.out.name}"'';
            by = "namespace, service";
            instance = "BetterDB ${scope.namespaceName}/${name}";
          in
          {
            BetterDBDown = {
              expr = kix.targetDownExpr { selector = sel; };
              "for" = "5m";
              severity = "warning";
              summary = "BetterDB is down.";
              description = "Prometheus has scraped no ${instance} target for 5 minutes, so the Valkey it monitors has no BetterDB history or anomaly detection. Check the pod and its logs.";
            };
            # betterdb_poll_stale is 1 once a connection has had no
            # successful poll for three poll intervals (15 seconds by
            # default); the sweep keeps that series while dropping the
            # connection's others.
            BetterDBPollStale = {
              expr = "max by (${by}, connection) (betterdb_poll_stale{${sel}}) == 1";
              "for" = "5m";
              severity = "warning";
              summary = "BetterDB cannot poll a monitored connection.";
              description = "${instance} has had no successful poll of connection {{ $labels.connection }} for 5 minutes. Check that the Valkey is up and that its password matches.";
            };
            # A connection gets a betterdb_poll_stale series at its first
            # poll after BetterDB connects. A Valkey unreachable since
            # BetterDB started, or one that refuses the password, shows as
            # no series while BetterDB is up.
            BetterDBNeverPolled = {
              expr = "(sum by (${by}) (up{${sel}}) > 0) unless on (${by}) count by (${by}) (betterdb_poll_stale{${sel}})";
              "for" = "10m";
              severity = "warning";
              summary = "BetterDB has not polled any connection.";
              description = "${instance} is up, but has not polled any connection for 10 minutes: the Valkey has been unreachable since BetterDB started, or refused its password. Check the pod logs. BetterDB reconnects to an unreachable Valkey on its own; after a refused password, fix the password and restart the pod.";
            };
          };
      } args
    )
  ];
}
