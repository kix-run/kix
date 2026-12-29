# Tests for kix/packages/experimental/betterdb: the variables the package
# owns or refuses, literal credentials in env, a license through env, the
# Valkey wiring in standalone and Sentinel mode and from an import, the
# storageType option, the database and its TLS setting, the memoryStorage
# and openRegistration warnings, the bootstrapAdmin owner, the route and the
# refusals it brings, the alert rules, and two instances in two namespaces.
#
# tryEval drops the message of a throw, so each refusal test also checks
# that the same cluster builds without the bad value.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  prometheusStub,
  ...
}:

let
  betterdbPackage = import ../../../packages/experimental/betterdb;
  valkeyPackage = import ../../../packages/stable/valkey;
  secretPackage = import ../../../packages/stable/secret;

  # Publishes what betterdb reads from a stackgres-database, without the
  # StackGres operator and cluster behind one.
  databaseStub =
    { lib, ... }:
    {
      meta = {
        version = "test";
        defaultAliases = [ "database" ];
      };
      options.tls = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };
      build =
        {
          self,
          config,
          scope,
          ...
        }:
        {
          credentials = scope.mkSecret {
            name = "database-credentials";
            keys = [
              "username"
              "password"
            ];
            stringData = {
              username = "betterdb";
              password = "test";
            };
          };
          root = {
            resource = self.credentials;
            out = {
              host = "postgres.${scope.namespaceName}.svc";
              port = "5432";
              database = "betterdb";
              credentials = self.credentials;
            }
            // lib.optionalAttrs config.tls { tls = true; };
          };
        };
    };

  secretsIn = ns: {
    instances.${ns} = {
      betterdb-auth-secret = {
        package = secretPackage;
        aliases = [ "authSecret" ];
        config.stringData.secret = "0123456789abcdef0123456789abcdef";
      };
      betterdb-encryption-key = {
        package = secretPackage;
        aliases = [ "encryptionKey" ];
        config.stringData.key = "0123456789abcdef";
      };
    };
  };

  managedValkey =
    {
      ns ? "monitoring",
      sentinel ? false,
    }:
    {
      instances.${ns} = {
        valkey = {
          package = valkeyPackage;
          config.sentinel.enabled = sentinel;
        };
        valkey-password = {
          package = secretPackage;
          aliases = [ "valkeyPassword" ];
          config.stringData.password = "test";
        };
      };
    };

  # An import without a password is cluster-scoped, so betterdb resolves it
  # from another namespace.
  importedValkey = {
    instances.cache.redis.package = eval.mkImport {
      from = valkeyPackage;
      out = {
        host = "valkey.example.net";
        port = "6379";
      };
    };
  };

  # The bootstrapAdmin secret, with the keys the package reads by default.
  adminIn = ns: keys: {
    instances.${ns}.betterdb-admin = {
      package = secretPackage;
      aliases = [ "bootstrapAdmin" ];
      config.stringData = lib.getAttrs keys {
        email = "owner@example.com";
        password = "correct horse battery";
      };
    };
  };

  clusterWith =
    {
      config ? { },
      valkey ? managedValkey { },
      database ? { },
      prometheus ? false,
      admin ? null,
    }:
    mkCluster [
      {
        instances.monitoring.betterdb = {
          package = betterdbPackage;
          inherit config;
        };
      }
      (secretsIn "monitoring")
      valkey
      (lib.optionalAttrs (database != null) {
        instances.monitoring.database = {
          package = databaseStub;
          config = database;
        };
      })
      (lib.optionalAttrs prometheus {
        instances.metrics.prometheus.package = prometheusStub;
      })
      (lib.optionalAttrs (admin != null) (adminIn "monitoring" admin))
    ];

  builds = cluster: !(evalFails cluster);

  deploymentOf = cluster: byName "betterdb" (ofKind "Deployment" (manifests cluster));
  containerOf = cluster: builtins.head (deploymentOf cluster).spec.template.spec.containers;
  envList = cluster: (containerOf cluster).env;
  envOf =
    cluster:
    builtins.listToAttrs (
      map (e: {
        inherit (e) name;
        value = e.value or e.valueFrom;
      }) (envList cluster)
    );

  base = clusterWith { };
  seeded = clusterWith {
    admin = [
      "email"
      "password"
    ];
  };
  memory = clusterWith {
    database = null;
    config.storageType = "memory";
  };
in
{
  # Each variable the package owns or refuses throws when env sets it, and
  # the cluster builds without it.
  betterdb-env-refusals =
    let
      refused = {
        DB_HOST = "elsewhere";
        DB_PORT = "6380";
        DB_PASSWORD = "x";
        DB_TLS = "true";
        DB_USERNAME = "admin";
        DB_AUTH_MODE = "certificate";
        DB_TLS_CA_FILE = "/ca.pem";
        SESSION_SECRET = "0123456789abcdef0123456789abcdef";
        PGUSER = "x";
        PGPASSWORD = "x";
        PGPASSFILE = "/x";
        STORAGE_AUTH_TOKEN = "x";
        STORAGE_SQLITE_FILEPATH = "/x";
        DB_TLS_CERT_FILE = "/x";
        DB_TLS_KEY_FILE = "/x";
        DB_TLS_KEY_PASSPHRASE = "x";
        CLOUD_MODE = "true";
        SENTINEL_AUTO_REGISTER_NODES = "true";
        STORAGE_TYPE = "postgres";
        STORAGE_URL = "postgresql://elsewhere";
        AUTH_SECRET = "x";
        ENCRYPTION_KEY = "x";
        PORT = "8080";
        NODE_ENV = "development";
        BETTERDB_DATA_DIR = "/data";
        PROMETHEUS_METRICS_ENABLED = "false";
        DB_NODE_USERNAME = "admin";
        DB_NODE_PASSWORD = "x";
        AUTH_BOOTSTRAP_EMAIL = "owner@example.com";
        AUTH_BOOTSTRAP_PASSWORD = "correct horse battery";
        AUTH_BOOTSTRAP_NAME = "Owner";
        AUTH_BOOTSTRAP_EMAIL_FILE = "/x";
        AUTH_BOOTSTRAP_PASSWORD_FILE = "/x";
      };
      accepted = lib.filter (
        n:
        builds (clusterWith {
          config.env.${n} = refused.${n};
        })
      ) (lib.attrNames refused);
    in
    (builds base && accepted == [ ]) || throw "betterdb env refusals accepted: ${toString accepted}";

  # A credential variable is refused as a literal string and accepted as a
  # secretKeyRef to a Secret managed outside Kix. Telemetry, the CVE feeds,
  # the betterdb.com sign-in broker, and OTLP ingest default to off and stay
  # overridable.
  betterdb-env-credentials-and-defaults =
    let
      env = envOf base;
      tokenRef = {
        valueFrom.secretKeyRef = {
          name = kixlib.untrackedRef "metrics-token";
          key = "token";
        };
      };
    in
    (
      evalFails (clusterWith {
        config.env.PROMETHEUS_METRICS_TOKEN = "literal";
      })
      && builds (clusterWith {
        config.env.PROMETHEUS_METRICS_TOKEN = tokenRef;
      })
      && env.BETTERDB_TELEMETRY == "false"
      && env.CVE_ENABLED == "false"
      && env.AUTH_BROKER_DISABLED == "true"
      && env.OTEL_INGEST_ENABLED == "false"
      &&
        (envOf (clusterWith {
          config.env.CVE_ENABLED = "true";
        })).CVE_ENABLED == "true"
    )
    || throw "betterdb env defaults: ${builtins.toJSON env}";

  # A license is optional and goes through env: the key as a secretKeyRef
  # builds and reaches the container, as a literal string it is refused,
  # and the other license settings pass through.
  betterdb-license-through-env =
    let
      keyRef = {
        valueFrom.secretKeyRef = {
          name = kixlib.untrackedRef "betterdb-license";
          key = "key";
        };
      };
      env = envOf (clusterWith {
        config.env = {
          BETTERDB_LICENSE_KEY = keyRef;
          LICENSE_CACHE_TTL_MS = "60000";
        };
      });
    in
    (
      env.BETTERDB_LICENSE_KEY.secretKeyRef.key == "key"
      && env.LICENSE_CACHE_TTL_MS == "60000"
      && evalFails (clusterWith {
        config.env.BETTERDB_LICENSE_KEY = "literal";
      })
      && evalFails (clusterWith {
        config.env.BETTERDB_OFFLINE_LICENSE = "literal";
      })
      && builds (clusterWith {
        config.env.BETTERDB_OFFLINE_LICENSE_FILE = "/licenses/offline.jwt";
      })
    )
    || throw "betterdb license env: ${builtins.toJSON env}";

  # Standalone: the Valkey port, no Sentinel registration, and the password
  # from the valkey's Secret.
  betterdb-standalone-valkey =
    let
      env = envOf base;
    in
    (
      env.DB_PORT == "6379"
      && lib.hasPrefix "valkey.monitoring.svc." env.DB_HOST
      && env.DB_PASSWORD.secretKeyRef.key == "password"
      && env.DB_TLS == "false"
      && !(env ? SENTINEL_AUTO_REGISTER_NODES)
      && !(env ? DB_NODE_PASSWORD)
      && !(env ? AUTH_PUBLIC_URL)
    )
    || throw "betterdb standalone env: ${builtins.toJSON env}";

  # Sentinel: BetterDB connects to the Sentinel port, registers the data
  # nodes behind it, and gives them the valkey's password.
  betterdb-sentinel-valkey =
    let
      env = envOf (clusterWith {
        valkey = managedValkey { sentinel = true; };
      });
    in
    (
      env.DB_PORT == "26379"
      && env.SENTINEL_AUTO_REGISTER_NODES == "true"
      && env.DB_NODE_PASSWORD.secretKeyRef == env.DB_PASSWORD.secretKeyRef
    )
    || throw "betterdb sentinel env: ${builtins.toJSON env}";

  # An import without credentials sets no password and still refuses one in
  # env. Behind a Sentinel import without credentials, the data nodes get an
  # empty password, which turns on BetterDB's per-node reads.
  betterdb-imported-valkey =
    let
      cluster = clusterWith { valkey = importedValkey; };
      env = envOf cluster;
      sentinelEnv = envOf (clusterWith {
        valkey = {
          instances.cache.redis.package = eval.mkImport {
            from = valkeyPackage;
            out = {
              host = "valkey.example.net";
              port = "6379";
              sentinel = {
                port = "26379";
                primarySet = "mymaster";
              };
            };
          };
        };
      });
    in
    (
      env.DB_HOST == "valkey.example.net"
      && !(env ? DB_PASSWORD)
      && evalFails (clusterWith {
        valkey = importedValkey;
        config.env.DB_PASSWORD = "x";
      })
      && sentinelEnv.DB_NODE_PASSWORD == ""
      && !(sentinelEnv ? DB_PASSWORD)
      && sentinelEnv.DB_PORT == "26379"
    )
    || throw "betterdb imported valkey env: ${builtins.toJSON sentinelEnv}";

  # The default storageType reads the database. The login travels in
  # PGUSER and PGPASSWORD, so STORAGE_URL carries no password.
  betterdb-database-storage =
    let
      cluster = base;
      env = envOf cluster;
    in
    (
      env.STORAGE_TYPE == "postgres"
      && env.STORAGE_URL == "postgresql://postgres.monitoring.svc:5432/betterdb"
      && env.PGPASSWORD.secretKeyRef.key == "password"
      && env.PGUSER.secretKeyRef.key == "username"
      && (deploymentOf cluster).spec.template.metadata.annotations ? "checksum/database"
    )
    || throw "betterdb database env: ${builtins.toJSON env}";

  # A database that serves TLS gets TLS without certificate verification;
  # one without TLS does not.
  betterdb-database-tls =
    let
      tls = envOf (clusterWith {
        database.tls = true;
      });
      plain = envOf (clusterWith {
        database.tls = false;
      });
    in
    (tls.STORAGE_SSL_NO_VERIFY == "true" && !(plain ? STORAGE_SSL_NO_VERIFY))
    || throw "betterdb database TLS env: ${builtins.toJSON tls}";

  # storageType = "postgres" without a database is refused; "memory" builds
  # without one, sets STORAGE_TYPE=memory, and ignores a database in the
  # namespace.
  betterdb-storage-type =
    let
      memoryWithDb = envOf (clusterWith {
        config.storageType = "memory";
      });
    in
    (
      evalFails (clusterWith {
        database = null;
      })
      && evalFails (clusterWith {
        database = null;
        config = {
          storageType = "memory";
          env.STORAGE_URL = "postgresql://elsewhere";
        };
      })
      && (envOf memory).STORAGE_TYPE == "memory"
      && memoryWithDb.STORAGE_TYPE == "memory"
      && !(memoryWithDb ? STORAGE_URL)
    )
    || throw "betterdb storageType: ${builtins.toJSON (envOf memory)}";

  # The memoryStorage warning fires with storageType = "memory" only, and
  # says whether the next visitor or bootstrapAdmin makes the owner.
  # openRegistration fires for a route without bootstrapAdmin only.
  betterdb-warnings =
    let
      attrs = betterdbPackage {
        scope = {
          instanceName = "betterdb";
          namespaceName = "monitoring";
        };
        inherit lib;
        kix = kixlib;
      };
      warn =
        {
          storageType ? "postgres",
          host ? null,
          deps ? { },
        }:
        attrs.warnings {
          config = {
            inherit storageType;
            ingress.host = host;
          };
          inherit deps;
        };
      rules = ws: map (w: w.rule) ws;
      admin.bootstrapAdmin = { };
      inMemory = warn { storageType = "memory"; };
      inMemorySeeded = warn {
        storageType = "memory";
        deps = admin;
      };
      host = "betterdb.example.com";
    in
    (
      rules inMemory == [ "memoryStorage" ]
      && lib.hasInfix "next visitor" (builtins.head inMemory).message
      && lib.hasInfix "bootstrapAdmin owner" (builtins.head inMemorySeeded).message
      && warn { } == [ ]
      &&
        rules (warn {
          inherit host;
        }) == [ "openRegistration" ]
      &&
        warn {
          inherit host;
          deps = admin;
        } == [ ]
      &&
        rules (warn {
          inherit host;
          storageType = "memory";
          deps = admin;
        }) == [ "memoryStorage" ]
    )
    || throw "betterdb warnings: ${builtins.toJSON inMemory}";

  # bootstrapAdmin reaches BetterDB as two files on a read-only mount, never
  # as values in env, and without a checksum: BetterDB reads it only while it
  # has no users. env can name the owner. A secret without the password key
  # is refused, and so is WORKSPACE_DISABLED, with which BetterDB does not
  # start.
  betterdb-bootstrap-admin =
    let
      dep = deploymentOf seeded;
      c = containerOf seeded;
      env = envOf seeded;
      volume = lib.findFirst (v: v.name == "bootstrap-admin") null dep.spec.template.spec.volumes;
      volumeMount = lib.findFirst (m: m.name == "bootstrap-admin") null c.volumeMounts;
      baseVolumes = map (v: v.name) (deploymentOf base).spec.template.spec.volumes;
    in
    (
      env.AUTH_BOOTSTRAP_EMAIL_FILE == "/run/secrets/betterdb-bootstrap/email"
      && env.AUTH_BOOTSTRAP_PASSWORD_FILE == "/run/secrets/betterdb-bootstrap/password"
      && !(env ? AUTH_BOOTSTRAP_EMAIL)
      && !(env ? AUTH_BOOTSTRAP_PASSWORD)
      && volume.secret.secretName == "betterdb-admin"
      && volume.secret.defaultMode == 288
      &&
        map (i: i.key) volume.secret.items == [
          "email"
          "password"
        ]
      && volumeMount.mountPath == "/run/secrets/betterdb-bootstrap"
      && volumeMount.readOnly
      && dep.spec.template.metadata.annotations == (deploymentOf base).spec.template.metadata.annotations
      && !(lib.elem "bootstrap-admin" baseVolumes)
      && !((envOf base) ? AUTH_BOOTSTRAP_EMAIL_FILE)
      &&
        (envOf (clusterWith {
          admin = [
            "email"
            "password"
          ];
          config.env.AUTH_BOOTSTRAP_NAME = "Ops";
        })).AUTH_BOOTSTRAP_NAME == "Ops"
      && evalFails (clusterWith {
        admin = [ "email" ];
      })
      && evalFails (clusterWith {
        admin = [
          "email"
          "password"
        ];
        config.env.AUTH_BOOTSTRAP_PASSWORD_FILE = "/elsewhere";
      })
      && evalFails (clusterWith {
        admin = [
          "email"
          "password"
        ];
        config.env.AUTH_BOOTSTRAP_PASSWORD = {
          valueFrom.secretKeyRef = {
            name = kixlib.untrackedRef "owner";
            key = "password";
          };
        };
      })
      && evalFails (clusterWith {
        admin = [
          "email"
          "password"
        ];
        config.env.AUTH_BOOTSTRAP_EMAIL = "owner@example.com";
      })
      && evalFails (clusterWith {
        admin = [
          "email"
          "password"
        ];
        config.env.WORKSPACE_DISABLED = "true";
      })
    )
    || throw "betterdb bootstrapAdmin: ${builtins.toJSON env}";

  # TRUST_PROXY is set only when the UI is routed, lists the private ranges
  # behind a Gateway, and env can override it.
  betterdb-trust-proxy-when-routed =
    let
      host = "betterdb.example.com";
      routed = envOf (clusterWith {
        config.ingress.host = host;
      });
      overridden = envOf (clusterWith {
        config = {
          ingress.host = host;
          env.TRUST_PROXY = "10.0.0.0/8";
        };
      });
      behindGateway = envOf (mkCluster [
        {
          instances.monitoring.betterdb = {
            package = betterdbPackage;
            config.ingress.host = host;
          };
          instances.monitoring.database.package = databaseStub;
          instances.edge.gateway.package = eval.mkImport {
            out.gatewayRef = {
              name = "public";
              namespace = "edge";
            };
          };
        }
        (secretsIn "monitoring")
        (managedValkey { })
      ]);
    in
    (
      routed.TRUST_PROXY == "true"
      && behindGateway.TRUST_PROXY == "loopback,linklocal,uniquelocal"
      && !((envOf base) ? TRUST_PROXY)
      && overridden.TRUST_PROXY == "10.0.0.0/8"
    )
    || throw "betterdb TRUST_PROXY: ${builtins.toJSON routed}";

  # The UI is routed only when the instance names a host.
  betterdb-route-needs-host =
    let
      withNginx = cfg: [
        {
          instances.monitoring.betterdb = {
            package = betterdbPackage;
            config = cfg;
          };
          instances.monitoring.database.package = databaseStub;
          instances.ingress.ingressNginx.package = eval.mkImport {
            out.ingressClassName = "nginx";
          };
        }
        (secretsIn "monitoring")
        (managedValkey { })
      ];
      ingresses = cfg: ofKind "Ingress" (manifests (mkCluster (withNginx cfg)));
    in
    (
      ingresses { } == [ ]
      &&
        builtins.length (ingresses {
          ingress.host = "betterdb.example.com";
        }) == 1
    )
    || throw "betterdb routes without ingress.host";

  # A route refuses in-memory storage unless bootstrapAdmin creates the
  # owner, and refuses WORKSPACE_DISABLED; without a route both build. A
  # scraping prometheus refuses PROMETHEUS_METRICS_TOKEN, which the cluster
  # without one accepts.
  betterdb-route-and-scrape-refusals =
    let
      host = "betterdb.example.com";
      tokenRef = {
        valueFrom.secretKeyRef = {
          name = kixlib.untrackedRef "metrics-token";
          key = "token";
        };
      };
    in
    (
      evalFails (clusterWith {
        database = null;
        config = {
          storageType = "memory";
          ingress.host = host;
        };
      })
      && builds memory
      && builds (clusterWith {
        database = null;
        admin = [
          "email"
          "password"
        ];
        config = {
          storageType = "memory";
          ingress.host = host;
        };
      })
      && builds (clusterWith {
        config.ingress.host = host;
      })
      && evalFails (clusterWith {
        config = {
          ingress.host = host;
          env.WORKSPACE_DISABLED = "true";
        };
      })
      && builds (clusterWith {
        config.env.WORKSPACE_DISABLED = "true";
      })
      && evalFails (clusterWith {
        prometheus = true;
        config.env.PROMETHEUS_METRICS_TOKEN = tokenRef;
      })
      && builds (clusterWith {
        config.env.PROMETHEUS_METRICS_TOKEN = tokenRef;
      })
    )
    || throw "betterdb route and scrape refusals";

  # One replica at every level, Recreate, and the probes on the endpoint
  # that does not dial the Valkey.
  betterdb-singleton =
    let
      dep = deploymentOf base;
      c = containerOf base;
    in
    (
      dep.spec.replicas == 1
      && dep.spec.strategy.type == "Recreate"
      && c.livenessProbe.httpGet.path == "/api/health/live"
      && c.readinessProbe.httpGet.path == "/api/health/live"
      && c.securityContext.readOnlyRootFilesystem
    )
    || throw "betterdb deployment: ${builtins.toJSON dep.spec}";

  # With a prometheus provider the ServiceMonitor scrapes the metrics path
  # and every alert selects this instance's Service. With metrics.enabled =
  # false, or without the provider, neither renders and the app's endpoint
  # is switched off.
  betterdb-alerts =
    let
      scraped = manifests (clusterWith {
        prometheus = true;
      });
      rules = byName "betterdb-alerts" (ofKind "PrometheusRule" scraped);
      exprs = lib.concatMap (g: map (r: r.expr) g.rules) rules.spec.groups;
      monitor = byName "betterdb" (ofKind "ServiceMonitor" scraped);
      off = clusterWith {
        prometheus = true;
        config.metrics.enabled = false;
      };
    in
    (
      builtins.length exprs == 3
      && lib.all (e: lib.hasInfix ''namespace="monitoring", service="betterdb"'' e) exprs
      && (builtins.head monitor.spec.endpoints).path == "/api/prometheus/metrics"
      && ofKind "ServiceMonitor" (manifests base) == [ ]
      && !(lib.any (r: r.metadata.name == "betterdb-alerts") (ofKind "PrometheusRule" (manifests off)))
      && !(lib.any (m: m.metadata.name == "betterdb") (ofKind "ServiceMonitor" (manifests off)))
      && (envOf off).PROMETHEUS_METRICS_ENABLED == "false"
    )
    || throw "betterdb alerts: ${builtins.toJSON exprs}";

  # Two instances in two namespaces, each on its own valkey, build together:
  # one on a database and a standalone valkey, one in memory on Sentinel.
  betterdb-two-namespaces =
    builds (mkCluster [
      {
        instances.team-a.betterdb.package = betterdbPackage;
        instances.team-a.database.package = databaseStub;
        instances.team-b.betterdb = {
          package = betterdbPackage;
          config.storageType = "memory";
        };
      }
      (secretsIn "team-a")
      (secretsIn "team-b")
      (managedValkey { ns = "team-a"; })
      (managedValkey {
        ns = "team-b";
        sentinel = true;
      })
    ])
    || throw "betterdb in two namespaces does not build";
}
