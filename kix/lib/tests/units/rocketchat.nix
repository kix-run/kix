# Tests for kix/packages/experimental/rocketchat: the variables the package
# owns, the credentials env refuses as strings, the address it takes from env
# or a route, the mongodbDatabase versions and s3Bucket stand-ins it refuses,
# the settings each optional dependency renders, the mail server it refuses,
# the metrics switch, the usage report warning, the network policy for a
# database or a bucket outside the cluster, and two instances in two
# namespaces.
#
# The database and the bucket are kix.mkImport stand-ins beside their
# secrets. Nothing routes to the instance, so ROOT_URL comes from env. tryEval
# drops a throw's message, so each refusal is checked with evalFails beside a
# passing control.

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
  rocketchatPackage = import ../../../packages/experimental/rocketchat;
  secretPackage = import ../../../packages/stable/secret;

  rootUrl = "https://chat.example.org";

  login = username: {
    package = secretPackage;
    config.stringData = {
      inherit username;
      password = "test";
    };
  };

  implicitRelay = {
    host = "smtp.example.org";
    port = "465";
    tls = "implicit";
    from = "noreply@example.org";
  };

  externalBucket = {
    url = "https://s3.example.net";
    bucket = "uploads";
    region = "eu-central-1";
  };

  # One Rocket.Chat and its dependencies in namespace `ns`. `bucket` and
  # `relay` are the outs of stand-ins, null for none.
  chatIn =
    {
      ns,
      env ? { },
      rootUrlSet ? true,
      config ? { },
      database ? { },
      bucket ? null,
      relay ? null,
      relayLogin ? true,
    }:
    { ref, ... }:
    {
      instances.${ns} = {
        rocketchat = {
          package = rocketchatPackage;
          config = config // {
            env = lib.optionalAttrs rootUrlSet { ROOT_URL = rootUrl; } // env;
          };
        };
        admin = login "admin" // {
          aliases = [ "adminCredentials" ];
        };
        chat-db-login = login "chat";
        chat-db = {
          aliases = [ "mongodbDatabase" ];
          package = eval.mkImport {
            scope = "namespace";
            out = {
              hosts = [ "db.example.org:27017" ];
              database = "chat";
              replicaSet = "rs0";
              credentials = ref.${ns}.chat-db-login;
            }
            // database;
          };
        };
      }
      // lib.optionalAttrs (bucket != null) {
        uploads-key = {
          package = secretPackage;
          config.stringData = {
            accessKeyId = "test";
            secretAccessKey = "test";
          };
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
      // lib.optionalAttrs (relay != null) (
        {
          smtp.package = eval.mkImport {
            scope = "namespace";
            out = relay // lib.optionalAttrs relayLogin { credentials = ref.${ns}.smtp-login; };
          };
        }
        // lib.optionalAttrs relayLogin { smtp-login = login "mailer"; }
      );
    };

  clusterWith =
    {
      modules ? [ ],
      ...
    }@args:
    mkCluster ([ (chatIn ({ ns = "chat"; } // removeAttrs args [ "modules" ])) ] ++ modules);

  deploymentOf = cluster: byName "rocketchat" (ofKind "Deployment" (manifests cluster));
  containerOf = cluster: builtins.head (deploymentOf cluster).spec.template.spec.containers;
  envOf =
    cluster:
    builtins.listToAttrs (
      map (e: {
        inherit (e) name;
        value = e.value or e.valueFrom;
      }) (containerOf cluster).env
    );
  setting = env: id: env."OVERWRITE_SETTING_${id}" or null;
  withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
in
{
  # The connection string expands the login defined before it.
  rocketchat-database-env =
    let
      cluster = clusterWith { };
      env = envOf cluster;
      names = map (e: e.name) (containerOf cluster).env;
      indexOf = n: lib.lists.findFirstIndex (x: x == n) null names;
    in
    (
      env.MONGO_URL
      == "mongodb://$(MONGODB_USERNAME):$(MONGODB_PASSWORD)@db.example.org:27017/chat?replicaSet=rs0&authSource=chat"
      && indexOf "MONGODB_USERNAME" < indexOf "MONGO_URL"
      && indexOf "MONGODB_PASSWORD" < indexOf "MONGO_URL"
      && env.MONGODB_PASSWORD.secretKeyRef.name == "chat-db-login"
      && env.ADMIN_PASS.secretKeyRef.name == "admin"
      && env.MOLECULER_ENCRYPTION_SECRET == env.MONGODB_PASSWORD
      && env.ROOT_URL == rootUrl
      && setting env "Site_Url" == rootUrl
      && setting env "Show_Setup_Wizard" == "completed"
    )
    || throw "rocketchat env: ${builtins.toJSON env}";

  # A database with a CA of its own gives Rocket.Chat the certificate at the
  # path the connection string names, and a new certificate restarts the pod.
  rocketchat-database-ca =
    let
      caCertificate = "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----\n";
      withCa =
        text:
        clusterWith {
          database = {
            tls = true;
            caCertificate = text;
          };
        };
      cluster = withCa caCertificate;
      caMount = c: lib.findFirst (m: m.mountPath == "/etc/mongodb-ca") null (containerOf c).volumeMounts;
      checksumOf = c: (deploymentOf c).spec.template.metadata.annotations."checksum/database-ca" or null;
      configMaps = c: ofKind "ConfigMap" (manifests c);
    in
    (
      (byName "rocketchat-mongodb-ca" (configMaps cluster)).data."ca.crt" == caCertificate
      && lib.hasSuffix "&tls=true&tlsCAFile=/etc/mongodb-ca/ca.crt" (envOf cluster).MONGO_URL
      && (caMount cluster).readOnly
      && checksumOf cluster != null
      && checksumOf cluster != checksumOf (withCa (caCertificate + caCertificate))
      && caMount (clusterWith { }) == null
      && checksumOf (clusterWith { }) == null
    )
    || throw "rocketchat database CA: ${builtins.toJSON { inherit (envOf cluster) MONGO_URL; }}";

  # Every variable the package owns throws when env sets it.
  rocketchat-owned-env-refused =
    let
      accepted =
        builtins.filter
          (
            name:
            !evalFails (clusterWith {
              env.${name} = "x";
              bucket = externalBucket;
              relay = implicitRelay;
            })
          )
          [
            "MONGO_URL"
            "MONGO_OPLOG_URL"
            "MONGODB_PASSWORD"
            "ADMIN_USERNAME"
            "ADMIN_PASS"
            "PORT"
            "BIND_IP"
            "PROMETHEUS_PORT"
            "OVERWRITE_SETTING_Prometheus_Enabled"
            "OVERWRITE_SETTING_SMTP_Host"
            "SMTP_Password"
            "OVERWRITE_SETTING_FileUpload_Storage_Type"
            "FileUpload_S3_Bucket"
            "FileUpload_S3_Proxy_Uploads"
          ];
    in
    (
      accepted == [ ]
      && !evalFails (clusterWith {
        env.OVERWRITE_SETTING_Accounts_RegistrationForm = "Disabled";
        bucket = externalBucket;
        relay = implicitRelay;
      })
    )
    || throw "rocketchat env accepted owned names: ${builtins.toJSON accepted}";

  # A credential in env must be a source. As a string it would be readable in
  # the Nix store.
  rocketchat-literal-credentials-refused =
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
            "ROCKETCHAT_LICENSE"
            "REG_TOKEN"
            "Accounts_OAuth_Github_secret"
            "OVERWRITE_SETTING_LDAP_Authentication_Password"
            "OVERWRITE_SETTING_SMTP_Password"
            "OVERWRITE_SETTING_FileUpload_S3_AWSSecretAccessKey"
            "OVERWRITE_SETTING_FileUpload_GoogleStorage_Secret"
            "OVERWRITE_SETTING_Accounts_OAuth_Custom-Kc-secret"
            "OVERWRITE_SETTING_Push_apn_key"
            "Enterprise_License"
            "INITIAL_USER"
          ];
      fine = clusterWith {
        env.ROCKETCHAT_LICENSE.valueFrom.secretKeyRef = {
          name = kixlib.untrackedRef "chat-licence";
          key = "licence";
        };
      };
    in
    (accepted == [ ] && !evalFails fine)
    || throw "rocketchat env accepted literal credentials: ${builtins.toJSON accepted}";

  # Without a route and without env.ROOT_URL there is no address to use.
  rocketchat-root-url-required =
    (
      evalFails (clusterWith {
        rootUrlSet = false;
      })
      && !evalFails (clusterWith { })
    )
    || throw "rocketchat evaluated without an address, or the control failed";

  # The Deployment carries the major.minor of the image tag, and its pod does
  # not.
  rocketchat-data-version =
    let
      got = dataVersionsOf (
        manifests (clusterWith {
          config.image = {
            tag = "9.1.2";
            digest = null;
          };
        })
      );
    in
    got == {
      "Deployment/rocketchat" = "9.1";
    }
    || throw "rocketchat data versions: ${builtins.toJSON got}";

  # MongoDB before 7.0 is refused. A version the stand-in does not know, and
  # 8.0, pass.
  rocketchat-mongodb-version =
    (
      evalFails (clusterWith {
        database.version = "6.0.20";
      })
      && !evalFails (clusterWith {
        database.version = "8.0.38";
      })
      && !evalFails (clusterWith {
        database.version = null;
      })
    )
    || throw "rocketchat MongoDB version check";

  # With a bucket, files go to it and Rocket.Chat passes them on. Without
  # one, files go to MongoDB, unless env names another store. A bucket that expires objects or a key
  # that cannot read and write is refused.
  rocketchat-bucket =
    let
      env = envOf (clusterWith {
        bucket = externalBucket // {
          pathStyle = true;
        };
      });
      none = envOf (clusterWith { });
      other = envOf (clusterWith {
        env.OVERWRITE_SETTING_FileUpload_Storage_Type = "FileSystem";
      });
    in
    (
      setting env "FileUpload_Storage_Type" == "AmazonS3"
      && setting env "FileUpload_S3_Bucket" == "uploads"
      && setting env "FileUpload_S3_BucketURL" == "https://s3.example.net"
      && setting env "FileUpload_S3_ForcePathStyle" == "true"
      && setting env "FileUpload_S3_Proxy_Uploads" == "true"
      && (setting env "FileUpload_S3_AWSSecretAccessKey").secretKeyRef.name == "uploads-key"
      && setting none "FileUpload_Storage_Type" == "GridFS"
      && setting other "FileUpload_Storage_Type" == "FileSystem"
      && evalFails (clusterWith {
        bucket = externalBucket // {
          expireAfterDays = 30;
        };
      })
      && evalFails (clusterWith {
        bucket = externalBucket // {
          permissions.write = false;
        };
      })
      && evalFails (clusterWith {
        bucket = externalBucket // {
          permissions.read = false;
        };
      })
      && !evalFails (clusterWith {
        bucket = externalBucket // {
          expireAfterDays = null;
          permissions = {
            read = true;
            write = true;
          };
        };
      })
    )
    || throw "rocketchat bucket: ${builtins.toJSON env}";

  # The mail server's settings by TLS mode. STARTTLS with a login is refused,
  # because Rocket.Chat would send the password in clear text when the server
  # does not offer it.
  rocketchat-mail =
    let
      implicit = envOf (clusterWith {
        relay = implicitRelay;
      });
      plain = envOf (clusterWith {
        relay = implicitRelay // {
          port = "25";
          tls = "none";
          external = false;
        };
        relayLogin = false;
        config.mail.from = "chat@example.org";
      });
      starttls =
        relayLogin:
        clusterWith {
          relay = implicitRelay // {
            port = "587";
            tls = "starttls";
          };
          inherit relayLogin;
        };
    in
    (
      setting implicit "SMTP_Protocol" == "smtps"
      && setting implicit "SMTP_IgnoreTLS" == "false"
      && setting implicit "From_Email" == "noreply@example.org"
      && (setting implicit "SMTP_Password").secretKeyRef.name == "smtp-login"
      && setting plain "SMTP_Protocol" == "smtp"
      && setting plain "SMTP_IgnoreTLS" == "true"
      && setting plain "SMTP_Password" == ""
      && setting plain "From_Email" == "chat@example.org"
      && setting (envOf (clusterWith { })) "SMTP_Host" == null
      && evalFails (starttls true)
      && !evalFails (starttls false)
    )
    || throw "rocketchat mail: ${builtins.toJSON { inherit implicit plain; }}";

  # `metrics.enabled` alone decides the pod's metrics, so a prometheus
  # dependency leaves the pod template as it was.
  rocketchat-metrics =
    let
      template = args: (deploymentOf (clusterWith args)).spec.template;
      on = template { };
      off = envOf (clusterWith {
        config.metrics.enabled = false;
      });
      rules = alertRulesOf "PrometheusRule" "rocketchat" (
        manifests (clusterWith {
          modules = [ withPrometheus ];
        })
      );
    in
    (
      on == template { modules = [ withPrometheus ]; }
      && setting (envOf (clusterWith { })) "Prometheus_Enabled" == "true"
      && setting off "Prometheus_Enabled" == "false"
      && !(off ? PROMETHEUS_PORT)
      && builtins.attrNames rules == [ "RocketChatDown" ]
      && allSelect ''namespace="chat",job="rocketchat"'' rules
    )
    || throw "rocketchat metrics: ${builtins.toJSON { inherit on off; }}";

  # Turning usage reports off without a licence warns once.
  rocketchat-usage-report-warning =
    let
      warnings =
        env:
        builtins.filter (w: (w.option or null) == "env")
          (clusterWith { inherit env; }).instances.chat.rocketchat._diagnostics.warnings;
    in
    (
      builtins.length (warnings {
        RC_DISABLE_STATISTICS_REPORTING = "true";
      }) == 1
      &&
        builtins.length (warnings {
          RC_DISABLE_STATISTICS_REPORTING = "TRUE";
        }) == 1
      &&
        warnings {
          RC_DISABLE_STATISTICS_REPORTING = "true";
          ROCKETCHAT_LICENSE.valueFrom.secretKeyRef = {
            name = kixlib.untrackedRef "chat-licence";
            key = "licence";
          };
        } == [ ]
      && warnings { } == [ ]
    )
    || throw "rocketchat usage report warning";

  # A bucket outside the cluster on another port than 443 gets a policy of
  # its own. On 443 the package's static intent covers it.
  rocketchat-bucket-egress =
    let
      policies =
        url:
        map (p: p.metadata.name) (
          ofKind "CiliumNetworkPolicy" (
            manifests (clusterWith {
              bucket = externalBucket // {
                inherit url;
              };
              modules = [ netpolOn ];
            })
          )
        );
      other = policies "https://s3.example.net:9000";
      standard = policies "https://s3.example.net";
    in
    (
      builtins.elem "rocketchat-bucket-egress" other && !builtins.elem "rocketchat-bucket-egress" standard
    )
    || throw "rocketchat bucket egress: ${builtins.toJSON { inherit other standard; }}";

  # A database outside the cluster gets a policy for its port. The network
  # policy for one inside comes from the dependency.
  rocketchat-database-egress =
    let
      portsFor =
        hosts:
        map (p: lib.concatMap (r: map (x: x.port) (r.ports or [ ])) p.spec.egress) (
          builtins.filter (p: p.metadata.name == "rocketchat-database-egress") (
            ofKind "CiliumNetworkPolicy" (
              manifests (clusterWith {
                database = { inherit hosts; };
                modules = [ netpolOn ];
              })
            )
          )
        );
      outside = portsFor [
        "db-0.example.org:27017"
        "db-1.example.org:27018"
      ];
      inside = portsFor [ "mongodb-rs0-0.mongodb-rs0.data.svc.cluster.local:27017" ];
    in
    (
      outside == [
        [
          27017
          27018
        ]
      ]
      && inside == [ ]
    )
    || throw "rocketchat database egress: ${builtins.toJSON { inherit outside inside; }}";

  # Two instances of one name in two namespaces evaluate side by side.
  rocketchat-two-namespaces =
    let
      all = manifests (mkCluster [
        (chatIn { ns = "chat"; })
        (chatIn { ns = "support"; })
      ]);
      namespaces = map (d: d.metadata.namespace) (ofKind "Deployment" all);
    in
    lib.sort lib.lessThan namespaces == [
      "chat"
      "support"
    ]
    || throw "rocketchat in two namespaces: ${builtins.toJSON namespaces}";
}
