# Tests for kix/packages/experimental/glitchtip: the variables the package
# owns, the credentials env refuses as strings, the place for uploaded files,
# the number of pods and the update strategy that follow from it, the first
# administrator, the settings each optional dependency renders, the network
# policies, metrics behind an Ingress and behind a Gateway, and two instances
# in two namespaces.
#
# The database and the bucket are kix.mkImport stand-ins beside their secrets.
# Without a route, GLITCHTIP_URL comes from env. tryEval drops a throw's
# message, so each refusal is checked with evalFails beside a passing control.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  dataVersionsOf,
  netpolOn,
  alertRulesOf,
  allSelect,
  prometheusStub,
  ...
}:

let
  glitchtipPackage = import ../../../packages/experimental/glitchtip;
  secretPackage = import ../../../packages/stable/secret;

  siteUrl = "https://errors.example.org";

  secretWith = stringData: {
    package = secretPackage;
    config = { inherit stringData; };
  };
  login = secretWith {
    username = "glitchtip";
    password = "test";
  };

  externalBucket = {
    url = "https://s3.example.net";
    bucket = "uploads";
    region = "eu-central-1";
  };
  relay = {
    host = "smtp.example.org";
    port = "465";
    tls = "implicit";
    from = "noreply@example.org";
  };

  # One GlitchTip and its dependencies in namespace `ns`. `bucket` and
  # `smtp` are the outs of stand-ins, null for none. `claim` adds a volume
  # claim, which is the default without a bucket.
  trackerIn =
    {
      ns,
      env ? { },
      urlSet ? true,
      config ? { },
      deps ? { },
      availability ? null,
      database ? { },
      bucket ? null,
      claim ? bucket == null,
      smtp ? null,
      admin ? false,
    }:
    { ref, ... }:
    {
      instances.${ns} = {
        glitchtip = {
          package = glitchtipPackage;
          inherit deps;
          config = config // {
            env = lib.optionalAttrs urlSet { GLITCHTIP_URL = siteUrl; } // env;
          };
        }
        // lib.optionalAttrs (availability != null) { inherit availability; };
        tracker-key = secretWith { key = "test"; } // {
          aliases = [ "secretKey" ];
        };
        tracker-db-login = login;
        tracker-db = {
          aliases = [ "database" ];
          package = eval.mkImport {
            scope = "namespace";
            out = {
              host = "db.example.org";
              port = "5432";
              database = "glitchtip";
              credentials = ref.${ns}.tracker-db-login;
            }
            // database;
          };
        };
      }
      // lib.optionalAttrs claim {
        files = {
          package = import ../../../packages/stable/persistent-volume-claim;
          aliases = [ "storage" ];
          config = {
            size = "1Gi";
            storageClassName = kixlib.untrackedRef "standard";
          };
        };
      }
      // lib.optionalAttrs (bucket != null) {
        uploads-key = secretWith {
          accessKeyId = "test";
          secretAccessKey = "test";
        };
        uploads = {
          aliases = [ "s3Bucket" ];
          package = eval.mkImport {
            scope = "namespace";
            out = bucket // {
              credentials = ref.${ns}.uploads-key;
            };
          };
        };
      }
      // lib.optionalAttrs (smtp != null) {
        smtp-login = login;
        smtp.package = eval.mkImport {
          scope = "namespace";
          out = smtp // {
            credentials = ref.${ns}.smtp-login;
          };
        };
      }
      // lib.optionalAttrs admin {
        tracker-admin =
          secretWith {
            email = "admin@example.org";
            password = "test";
          }
          // {
            aliases = [ "adminCredentials" ];
          };
      };
    };

  clusterWith =
    {
      modules ? [ ],
      ...
    }@args:
    mkCluster ([ (trackerIn ({ ns = "errors"; } // removeAttrs args [ "modules" ])) ] ++ modules);

  deploymentOf = cluster: byName "glitchtip" (ofKind "Deployment" (manifests cluster));
  podOf = cluster: (deploymentOf cluster).spec.template.spec;
  containerOf = cluster: builtins.head (podOf cluster).containers;
  migrateOf = cluster: builtins.head (podOf cluster).initContainers;
  envOf =
    container:
    builtins.listToAttrs (
      map (e: {
        inherit (e) name;
        value = e.value or e.valueFrom;
      }) container.env
    );
  serverEnv = args: envOf (containerOf (clusterWith args));
  withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
  multiNode.cluster.capabilities.multiNode = true;

  # The instance behind a Gateway of envoy-gateway, or behind ingress-nginx.
  behindGateway =
    { ref, ... }:
    {
      instances.gwns = {
        gateway-api.package = import ../../../packages/experimental/gateway-api;
        envoy-gateway-controller.package = import ../../../packages/experimental/envoy-gateway-controller;
        gateway = {
          package = import ../../../packages/experimental/envoy-gateway;
          config.listeners = [
            {
              name = "http";
              port = 80;
              protocol = "HTTP";
              allowedRoutes.namespaces.from = "All";
            }
          ];
        };
      };
      instances.errors.glitchtip.deps.gateway = ref.gwns.gateway;
    };
  behindIngress.instances.ingress.ingress-nginx.package =
    import ../../../packages/experimental/ingress-nginx;
  routed = {
    urlSet = false;
    config.ingress.host = "errors.example.org";
  };
in
{
  # The settings of a small instance, and the same variables in both
  # containers.
  glitchtip-env =
    let
      cluster = clusterWith { };
      env = envOf (containerOf cluster);
    in
    (
      env.DATABASE_HOST == "db.example.org"
      && env.DATABASE_PASSWORD.secretKeyRef.name == "tracker-db-login"
      && env.SECRET_KEY.secretKeyRef.key == "key"
      && env.GLITCHTIP_URL == siteUrl
      && env.CSRF_TRUSTED_ORIGINS == siteUrl
      && lib.hasPrefix "errors.example.org,glitchtip," env.ALLOWED_HOSTS
      && env.VALKEY_URL == ""
      && env.SKIP_INIT == "true"
      && env.ENABLE_USER_REGISTRATION == "false"
      && env.GLITCHTIP_ENABLE_UPTIME == "true"
      && env.ENABLE_OBSERVABILITY_API == "false"
      && !(env ? DATABASE_SSLMODE)
      && !(env ? EMAIL_HOST)
      && !(env ? AWS_S3_ENDPOINT_URL)
      && env == envOf (migrateOf cluster)
    )
    || throw "glitchtip env: ${builtins.toJSON env}";

  # Without a route and without env.GLITCHTIP_URL there is no address to use.
  glitchtip-url-required =
    (
      evalFails (clusterWith {
        urlSet = false;
      })
      && !evalFails (clusterWith { })
    )
    || throw "glitchtip evaluated without an address, or the control failed";

  # Every variable the package owns throws when env sets it.
  glitchtip-owned-env-refused =
    let
      full =
        env:
        clusterWith {
          inherit env;
          bucket = externalBucket;
          smtp = relay;
        };
      secretRef.valueFrom.secretKeyRef = {
        name = kixlib.untrackedRef "other";
        key = "value";
      };
      accepted =
        builtins.filter
          (
            name:
            !evalFails (full {
              ${name} = secretRef;
            })
          )
          [
            "DATABASE_URL"
            "DATABASE_PASSWORD"
            "DATABASE_PASSWORD_FILE"
            "SECRET_KEY"
            "SECRET_KEY_FILE"
            "REDIS_URL"
            "VALKEY_HOST"
            "INITIAL_USER_PASSWORD"
            "POD_IP"
            "PORT"
            "SKIP_INIT"
            "SERVER_ROLE"
            "GLITCHTIP_DOMAIN"
            "ENABLE_USER_REGISTRATION"
            "GLITCHTIP_ENABLE_UPTIME"
            "ENABLE_OBSERVABILITY_API"
            "AWS_S3_ENDPOINT_URL"
            "AWS_SECRET_ACCESS_KEY"
            "EMAIL_URL"
            "EMAIL_HOST_PASSWORD"
            "DEFAULT_FROM_EMAIL"
          ];
    in
    (
      accepted == [ ]
      && !evalFails (full {
        GLITCHTIP_RETENTION_DAYS = "30";
      })
    )
    || throw "glitchtip env accepted owned names: ${builtins.toJSON accepted}";

  # A credential in env must be a source. As a string it would be readable in
  # the Nix store.
  glitchtip-literal-credentials-refused =
    let
      accepted =
        builtins.filter
          (
            name:
            !evalFails (clusterWith {
              env.${name} = "x";
            })
          )
          [
            "MAILGUN_API_KEY"
            "MAINTENANCE_DATABASE_URL"
            "STRIPE_SECRET_KEY"
          ];
    in
    (
      accepted == [ ]
      && !evalFails (clusterWith {
        env.MAILGUN_API_KEY.valueFrom.secretKeyRef = {
          name = kixlib.untrackedRef "mailgun";
          key = "key";
        };
      })
    )
    || throw "glitchtip env accepted literal credentials: ${builtins.toJSON accepted}";

  # Uploaded files need one place, so none and two are refused.
  glitchtip-one-file-store =
    (
      evalFails (clusterWith {
        claim = false;
      })
      && evalFails (clusterWith {
        bucket = externalBucket;
        claim = true;
      })
      && !evalFails (clusterWith {
        bucket = externalBucket;
      })
      && !evalFails (clusterWith { })
    )
    || throw "glitchtip file store check";

  # Only a bucket lets two pods run and lets an update keep the old pod until
  # the new one serves. A claim stops the availability level at `none`.
  glitchtip-copies =
    let
      shape =
        args:
        let
          d = deploymentOf (clusterWith (args // { modules = [ multiNode ]; }));
        in
        {
          inherit (d.spec) replicas;
          strategy = d.spec.strategy.type;
          mounts = map (m: m.mountPath) (builtins.head d.spec.template.spec.containers).volumeMounts;
        };
      got = {
        claim = shape { };
        bucket = shape {
          bucket = externalBucket;
          availability = "none";
        };
        two = shape {
          bucket = externalBucket;
          availability = "node";
        };
      };
    in
    got == {
      claim = {
        replicas = 1;
        strategy = "Recreate";
        mounts = [
          "/tmp"
          "/code/uploads"
        ];
      };
      bucket = {
        replicas = 1;
        strategy = "RollingUpdate";
        mounts = [ "/tmp" ];
      };
      two = {
        replicas = 2;
        strategy = "RollingUpdate";
        mounts = [ "/tmp" ];
      };
    }
    || throw "glitchtip copies: ${builtins.toJSON got}";

  # A bucket that expires objects, or a key that cannot read and write, is
  # refused.
  glitchtip-bucket =
    let
      env = serverEnv { bucket = externalBucket; };
      with' = more: clusterWith { bucket = externalBucket // more; };
    in
    (
      env.AWS_S3_ENDPOINT_URL == "https://s3.example.net"
      && env.AWS_STORAGE_BUCKET_NAME == "uploads"
      && env.AWS_DEFAULT_REGION == "eu-central-1"
      && env.AWS_SECRET_ACCESS_KEY.secretKeyRef.name == "uploads-key"
      && evalFails (with' {
        expireAfterDays = 30;
      })
      && evalFails (with' {
        permissions.write = false;
      })
      && evalFails (with' {
        permissions.read = false;
      })
      && !evalFails (with' {
        expireAfterDays = null;
        permissions = {
          read = true;
          write = true;
        };
      })
    )
    || throw "glitchtip bucket: ${builtins.toJSON env}";

  # The first administrator's login reaches the init container and no other,
  # since the server does not read it.
  glitchtip-administrator =
    let
      cluster = clusterWith { admin = true; };
      init = envOf (migrateOf cluster);
      server = envOf (containerOf cluster);
    in
    (
      init.INITIAL_USER_EMAIL.secretKeyRef.name == "tracker-admin"
      && init.INITIAL_USER_PASSWORD.secretKeyRef.key == "password"
      && !(server ? INITIAL_USER_EMAIL)
      && !(server ? INITIAL_USER_PASSWORD)
      && !(envOf (migrateOf (clusterWith { })) ? INITIAL_USER_EMAIL)
    )
    || throw "glitchtip administrator: ${builtins.toJSON init}";

  # The queue is in PostgreSQL. A Valkey's URL is accepted from a secret.
  glitchtip-valkey-url =
    let
      fromSecret.valueFrom.secretKeyRef = {
        name = kixlib.untrackedRef "valkey-url";
        key = "url";
      };
    in
    (
      (serverEnv { }).VALKEY_URL == ""
      && (serverEnv { env.VALKEY_URL = fromSecret; }).VALKEY_URL.secretKeyRef.name == "valkey-url"
      && evalFails (clusterWith {
        env.VALKEY_URL = null;
      })
      && evalFails (clusterWith {
        env.VALKEY_URL = "redis://:test@valkey.example.org:6379/0";
      })
    )
    || throw "glitchtip valkey: ${builtins.toJSON (serverEnv { }).VALKEY_URL}";

  # Django compares origins without a path.
  glitchtip-csrf-origin =
    let
      env = serverEnv { env.GLITCHTIP_URL = "https://example.org:8443/glitchtip/"; };
    in
    (
      env.CSRF_TRUSTED_ORIGINS == "https://example.org:8443"
      && evalFails (clusterWith {
        env.GLITCHTIP_URL = "errors.example.org";
      })
    )
    || throw "glitchtip origin: ${env.CSRF_TRUSTED_ORIGINS}";

  # The package runs one major version.
  glitchtip-major-version =
    let
      tagged =
        tag:
        clusterWith {
          config.image = {
            inherit tag;
            digest = null;
          };
        };
    in
    (
      evalFails (tagged "6.2.6")
      && evalFails (tagged "8.0.0")
      && evalFails (tagged "latest")
      && !evalFails (tagged "7.0.2")
    )
    || throw "glitchtip accepted another major version or none, or the control failed";

  # Without an administrator, the first visitor can create an account.
  glitchtip-first-visitor-warning =
    let
      attrs = glitchtipPackage {
        scope = {
          instanceName = "glitchtip";
          namespaceName = "errors";
        };
        inherit lib;
        kix = kixlib;
        availability = "none";
      };
      rules =
        registration: deps:
        map (w: w.rule) (
          attrs.warnings {
            config = { inherit registration; };
            inherit deps;
          }
        );
    in
    (
      rules false { } == [ "firstVisitor" ]
      && rules false { adminCredentials = { }; } == [ ]
      && rules true { } == [ ]
    )
    || throw "glitchtip warnings: ${builtins.toJSON (rules false { })}";

  # The mail server's settings by TLS mode, and the sender.
  glitchtip-mail =
    let
      implicit = serverEnv { smtp = relay; };
      starttls = serverEnv {
        smtp = relay // {
          port = "587";
          tls = "starttls";
        };
        config.mail.from = "errors@example.org";
      };
    in
    (
      implicit.EMAIL_USE_SSL == "true"
      && implicit.EMAIL_USE_TLS == "false"
      && implicit.DEFAULT_FROM_EMAIL == "noreply@example.org"
      && implicit.EMAIL_HOST_PASSWORD.secretKeyRef.name == "smtp-login"
      && starttls.EMAIL_USE_SSL == "false"
      && starttls.EMAIL_USE_TLS == "true"
      && starttls.DEFAULT_FROM_EMAIL == "errors@example.org"
    )
    || throw "glitchtip mail: ${builtins.toJSON { inherit implicit starttls; }}";

  # The Deployment carries the version of the image tag, and its pod does not.
  glitchtip-data-version =
    let
      got = dataVersionsOf (
        manifests (clusterWith {
          config.image = {
            tag = "7.1.2";
            digest = null;
          };
        })
      );
    in
    got == {
      "Deployment/glitchtip" = "7.1.2";
    }
    || throw "glitchtip data versions: ${builtins.toJSON got}";

  # Uptime monitors need every port of public addresses. Without them, 443 is
  # enough. A server outside the cluster gets its port in a policy of its own.
  glitchtip-egress =
    let
      policies =
        args:
        builtins.listToAttrs (
          map (p: {
            inherit (p.metadata) name;
            value = p.spec.egress;
          }) (ofKind "CiliumNetworkPolicy" (manifests (clusterWith (args // { modules = [ netpolOn ]; }))))
        );
      on = policies {
        bucket = externalBucket // {
          url = "https://s3.example.net:9000";
        };
      };
      off = policies { config.uptimeMonitoring = false; };
      text = builtins.toJSON;
    in
    (
      lib.hasInfix "65535" (text on.glitchtip-internet-egress)
      && !lib.hasInfix "65535" (text off.glitchtip-internet-egress)
      && lib.hasInfix "443" (text off.glitchtip-internet-egress)
      && lib.all (port: lib.hasInfix port (text on.glitchtip-outside-egress)) [
        "5432"
        "9000"
      ]
      && (serverEnv { config.uptimeMonitoring = false; }).GLITCHTIP_ENABLE_UPTIME == "false"
    )
    || throw "glitchtip egress: ${text { inherit on off; }}";

  # Under an enforcer, a server at a cluster address that Kix does not run has
  # no policy, so it is refused.
  glitchtip-unknown-cluster-host =
    let
      inside =
        modules:
        clusterWith {
          database.host = "db.other.svc.cluster.local";
          inherit modules;
        };
    in
    (evalFails (inside [ netpolOn ]) && !evalFails (inside [ ]))
    || throw "glitchtip cluster host check";

  # GlitchTip serves /metrics on its public port. A Gateway keeps it off the
  # route, and an Ingress cannot, so metrics behind an Ingress are refused,
  # also when the instance has an HTTPRoute as well and that is its primary.
  glitchtip-metrics-route =
    let
      on = lib.recursiveUpdate routed { config.metrics.enabled = true; };
      route =
        args:
        builtins.head (
          builtins.filter (r: r.metadata.namespace or "" == "errors") (
            ofKind "HTTPRoute" (manifests (clusterWith (args // { modules = [ behindGateway ]; })))
          )
        );
      redirects =
        r:
        builtins.filter (
          rule: lib.any (m: lib.hasSuffix "/metrics" (m.path.value or "")) (rule.matches or [ ])
        ) r.spec.rules;
      paths = r: lib.concatMap (rule: map (m: m.path) rule.matches) (redirects r);
      exact = map (value: {
        type = "Exact";
        inherit value;
      });
      both =
        primary: args:
        clusterWith (
          lib.recursiveUpdate args { config.ingress = { inherit primary; }; }
          // {
            modules = [
              behindGateway
              behindIngress
            ];
          }
        );
    in
    (
      paths (route on) == exact [ "/metrics" ]
      &&
        paths (route (on // { env.BASE_PATH = "/tracker/"; })) == exact [
          "/metrics"
          "/tracker/metrics"
        ]
      &&
        paths (
          route (
            on
            // {
              env = {
                BASE_PATH = null;
                FORCE_SCRIPT_NAME = "/tracker";
              };
            }
          )
        ) == exact [
          "/metrics"
          "/tracker/metrics"
        ]
      && evalFails (
        clusterWith (
          on
          // {
            env.BASE_PATH = "tracker";
            modules = [ behindGateway ];
          }
        )
      )
      && redirects (route routed) == [ ]
      && evalFails (clusterWith (on // { modules = [ behindIngress ]; }))
      && !evalFails (clusterWith (routed // { modules = [ behindIngress ]; }))
      && lib.all (primary: evalFails (both primary on) && !evalFails (both primary routed)) [
        "ingress"
        "gateway"
      ]
    )
    || throw "glitchtip metrics route: ${builtins.toJSON (route on)}";

  # The alert needs both metrics.enabled and a prometheus dependency.
  glitchtip-alert =
    let
      rules =
        enabled:
        alertRulesOf "PrometheusRule" "glitchtip" (
          manifests (clusterWith {
            config.metrics.enabled = enabled;
            modules = [ withPrometheus ];
          })
        );
    in
    (
      builtins.attrNames (rules true) == [ "GlitchTipDown" ]
      && allSelect ''namespace="errors",job="glitchtip"'' (rules true)
      && rules false == null
      && !evalFails (clusterWith {
        config.metrics.enabled = true;
      })
    )
    || throw "glitchtip alert: ${builtins.toJSON (rules true)}";

  # Two instances of one name in two namespaces evaluate side by side.
  glitchtip-two-namespaces =
    let
      all = manifests (mkCluster [
        (trackerIn { ns = "errors"; })
        (trackerIn { ns = "staging"; })
      ]);
      namespaces = map (d: d.metadata.namespace) (ofKind "Deployment" all);
    in
    lib.sort lib.lessThan namespaces == [
      "errors"
      "staging"
    ]
    || throw "glitchtip in two namespaces: ${builtins.toJSON namespaces}";
}
