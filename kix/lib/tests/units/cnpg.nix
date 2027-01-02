# Tests for the CloudNativePG packages: the refusals of cnpg-operator,
# cnpg-cluster, cnpg-database, cnpg-barman-cloud, and cnpg-pooler, each
# beside a positive control, the rendered Cluster, Database, DatabaseRole,
# backups, and Pooler, the webhook check that every postgresql.cnpg.io
# custom resource waits for, the vendored sources' release, and the alert
# rules of cnpg-operator and cnpg-cluster and what each is gated on, and
# cnpg-database's refusal of the removed password options and its
# sources of the password.

{
  lib,
  eval,
  kixlib,
  kixKeys,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  singleNode,
  netpolOn,
  alertRulesOf,
  allSelect,
  prometheusStub,
  failedMessages,
  sourceUrls,
  ...
}:

let
  operatorPackage = import ../../../packages/stable/cnpg-operator;
  clusterPackage = import ../../../packages/stable/cnpg-cluster;
  databasePackage = import ../../../packages/experimental/cnpg-database;
  stackgresOperatorPackage = import ../../../packages/experimental/stackgres-operator;
  stackgresClusterPackage = import ../../../packages/experimental/stackgres-cluster;
  barmanPackage = import ../../../packages/experimental/cnpg-barman-cloud;
  poolerPackage = import ../../../packages/experimental/cnpg-pooler;
  certManagerPackage = import ../../../packages/experimental/cert-manager;
  ciliumPackage = import ../../../packages/experimental/cilium;
  secretPackage = import ../../../packages/stable/secret;
  secretRefPackage = import ../../../packages/stable/secret-ref;
  serviceRefPackage = import ../../../packages/experimental/service-ref;
  flavor = name: import (../../flavors + "/${name}.nix");
  ci = kixlib.cloudIdentity;

  says = fragment: messages: builtins.any (m: lib.hasInfix fragment m) messages;

  # A package's `assertions` or `warnings` (`kind`) for `config`, with
  # `clusterConfig` and `deps` as the build passes them.
  failedOf =
    kind:
    {
      package,
      instanceName ? "postgres",
      namespaceName ? "data",
      config ? { },
      clusterConfig ? { },
      deps ? { },
    }:
    let
      attrs = eval.callPackagePhase1 {
        inherit package;
        scope = { inherit instanceName namespaceName; };
      };
      evaluated = eval.evaluateInstanceConfig {
        packageOptions = attrs.options;
        instCfg.config.imports = [ config ];
        inherit namespaceName instanceName;
      };
    in
    (attrs.${kind} or (_: [ ])) {
      config = evaluated;
      inherit clusterConfig deps;
    };

  # Like failedMessages, with `deps`.
  failedMessagesWith =
    args:
    map (a: a.message) (
      builtins.filter (a: !a.assertion) (failedOf "assertions" ({ instanceName = "app-db"; } // args))
    );

  # The password secret of a cnpg-database: a packages.secret with a SOPS
  # source.
  sopsPassword = {
    package = secretPackage;
    config = {
      source = ./cnpg.nix;
      keys = [ "password" ];
    };
  };

  # The operator, a cluster `postgres`, and, unless `database` is null, a
  # cnpg-database `app-db` beside it, with `password` as its password
  # dependency `app-db-password` unless that is null.
  cnpg =
    {
      operatorConfig ? { },
      clusterConfig ? { },
      database ? { },
      password ? sopsPassword,
      extra ? { },
    }:
    mkCluster [
      (
        { ref, ... }:
        {
          instances.cnpg-system.cnpg-operator = {
            package = operatorPackage;
            config = operatorConfig;
          };
          instances.data = {
            postgres = {
              package = clusterPackage;
              config = clusterConfig;
            };
          }
          // lib.optionalAttrs (database != null) {
            app-db = {
              package = databasePackage;
              config = database;
            }
            // lib.optionalAttrs (password != null) {
              deps.password = ref.data.app-db-password;
            };
          }
          // lib.optionalAttrs (database != null && password != null) {
            app-db-password = password;
          };
        }
      )
      extra
    ];
  ms = cluster: manifests cluster;
  clusterSpec = cluster: (byName "postgres" (ofKind "Cluster" (ms cluster))).spec;
  dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";
  hashOf = r: builtins.unsafeDiscardStringContext r.out.identityHash;

  # The operator and a cluster `postgres` that imports from `old-db`, a
  # service-ref in `legacy` for a Service Kix does not manage, with the
  # password in the secret `old-db-password`. `deps` replaces the wiring,
  # `extra` adds instances to `data`, and `modules` are added to the
  # cluster.
  imported =
    {
      importConfig ? {
        databases = [ "registry" ];
        user = "postgres";
        sslMode = "require";
      },
      extraSpec ? {
        bootstrap.initdb = {
          database = "registry";
          owner = "harbor";
        };
      },
      deps ? ref: {
        importSource = ref.legacy.old-db;
        importPassword = ref.data.old-db-password;
      },
      extra ? { },
      modules ? [ ],
    }:
    mkCluster (
      [
        (
          { ref, ... }:
          {
            instances.cnpg-system.cnpg-operator.package = operatorPackage;
            instances.legacy.old-db = {
              package = serviceRefPackage;
              config = {
                selector."app.example.com/cluster" = "old-db";
                ports = [
                  {
                    port = 5433;
                    targetPort = 5432;
                  }
                ];
              };
            };
            instances.data = {
              old-db-password = {
                package = secretPackage;
                config.stringData.password = "password";
              };
              postgres = {
                package = clusterPackage;
                deps = deps ref;
                config = {
                  import = importConfig;
                  inherit extraSpec;
                };
              };
            }
            // extra;
          }
        )
      ]
      ++ modules
    );

  # The operator, cert-manager, the plugin, S3 credentials, and a cluster
  # `postgres` with `backup` set. `storageCredentials`, when not null, is
  # wired as that dependency of `postgres`. `modules` are added to the
  # cluster.
  backups =
    {
      backup ? {
        destinationPath = "s3://backups/pg";
      },
      plugin ? true,
      pluginNamespace ? "cnpg-system",
      pluginConfig ? { },
      credentials ? {
        accessKeyId = "id";
        secretAccessKey = "key";
      },
      clusterExtraSpec ? { },
      storageCredentials ? null,
      modules ? [ ],
    }:
    mkCluster (
      [
        {
          instances.cnpg-system.cnpg-operator.package = operatorPackage;
          instances.cert-manager.cert-manager.package = certManagerPackage;
          instances.data = {
            postgres = {
              package = clusterPackage;
              config = {
                inherit backup;
                extraSpec = clusterExtraSpec;
              };
            }
            // lib.optionalAttrs (storageCredentials != null) {
              deps = { inherit storageCredentials; };
            };
          }
          // lib.optionalAttrs (credentials != null) {
            s3-credentials = {
              package = secretPackage;
              aliases = [ "storageCredentials" ];
              config.stringData = credentials;
            };
          };
        }
      ]
      ++ lib.optional plugin {
        instances.${pluginNamespace}.cnpg-barman-cloud = {
          package = barmanPackage;
          config = pluginConfig;
        };
      }
      ++ modules
    );

  # A cluster `postgres`, a cnpg-pooler `pooler` in front of it, and a
  # cnpg-database `app-db` on the pooler.
  pooled =
    {
      poolerConfig ? { },
      poolerNamespace ? "data",
      postgres ? clusterPackage,
      modules ? [ ],
    }:
    mkCluster (
      [
        (
          { ref, ... }:
          {
            instances.cnpg-system.cnpg-operator.package = operatorPackage;
            instances.stackgres-system = lib.optionalAttrs (postgres == stackgresClusterPackage) {
              stackgres-operator.package = stackgresOperatorPackage;
            };
            instances.data = {
              postgres.package = postgres;
              app-db = {
                package = databasePackage;
                deps.postgres = ref.${poolerNamespace}.pooler;
                deps.password = ref.data.app-db-password;
              };
              app-db-password = sopsPassword;
            };
          }
        )
        (
          { ref, ... }:
          {
            instances.${poolerNamespace}.pooler = {
              package = poolerPackage;
              deps.postgres = ref.data.postgres;
              config = poolerConfig;
            };
          }
        )
      ]
      ++ modules
    );
  # Backups to S3 with an AWS role in storageCredentials on `flavorName`,
  # with `cluster` merged into the cluster options and `extra` into the
  # arguments of `backups`.
  roleArn = "arn:aws:iam::111122223333:role/pg-backup";
  withRole =
    {
      flavorName ? "eks",
      identity ? ci.aws { inherit roleArn; },
      cluster ? { },
      extra ? { },
    }:
    backups (
      {
        credentials = null;
        storageCredentials = identity;
        modules = [
          (flavor flavorName)
          { inherit cluster; }
        ];
      }
      // extra
    );
  identityRecord = annotations: builtins.fromJSON annotations.${kixKeys.cloudIdentity};
in
{
  # Every postgresql.cnpg.io custom resource waits for the webhook check,
  # and the check is a server-side dry-run create of a Cluster.
  cnpg-operator-crd-handles-gated =
    let
      cluster = cnpg { };
      all = ms cluster;
      operator = cluster.instances.cnpg-system.cnpg-operator;
      jobHash = builtins.unsafeDiscardStringContext operator.raw.webhookCheck.out.identityHash;
      dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";
      customResources = builtins.filter (m: lib.hasPrefix "postgresql.cnpg.io/" m.apiVersion) all;
      ungated = map (m: "${m.kind}/${m.metadata.name}") (
        builtins.filter (m: !(lib.hasInfix jobHash (dependsOn m))) customResources
      );
      kinds = lib.unique (lib.naturalSort (map (m: m.kind) customResources));
      container = builtins.head (byName "cnpg-operator-webhook-check" (ofKind "Job" all))
        .spec.template.spec.containers;
    in
    (
      ungated == [ ]
      &&
        kinds == [
          "Cluster"
          "Database"
          "DatabaseRole"
        ]
      &&
        container.args == [
          "create"
          "--dry-run=server"
          "--output=name"
          "--filename=/check/cluster.json"
        ]
    )
    || throw "webhook-check gate: ${
      builtins.toJSON {
        inherit ungated kinds;
        inherit (container) args;
      }
    }";

  # The webhook configurations carry every entry of the release manifest,
  # name the operator's fixed Service, and leave caBundle to the operator.
  cnpg-operator-webhook-entries =
    let
      all = ms (cnpg {
        database = null;
      });
      entries = kind: (builtins.head (ofKind kind all)).webhooks;
      names = kind: map (w: w.name) (entries kind);
      services = lib.unique (
        map (w: w.clientConfig.service.name) (
          entries "MutatingWebhookConfiguration" ++ entries "ValidatingWebhookConfiguration"
        )
      );
      caBundles = builtins.filter (w: w.clientConfig ? caBundle) (
        entries "MutatingWebhookConfiguration" ++ entries "ValidatingWebhookConfiguration"
      );
    in
    (
      names "MutatingWebhookConfiguration" == [
        "mbackup.cnpg.io"
        "mcluster.cnpg.io"
        "mdatabase.cnpg.io"
        "mscheduledbackup.cnpg.io"
      ]
      &&
        names "ValidatingWebhookConfiguration" == [
          "vbackup.cnpg.io"
          "vcluster.cnpg.io"
          "vdatabase.cnpg.io"
          "vpooler.cnpg.io"
          "vscheduledbackup.cnpg.io"
        ]
      && services == [ "cnpg-webhook-service" ]
      && caBundles == [ ]
    )
    || throw "webhook entries: ${
      builtins.toJSON {
        mutating = names "MutatingWebhookConfiguration";
        validating = names "ValidatingWebhookConfiguration";
        inherit services;
      }
    }";

  # An operator image of another minor than the vendored definitions is
  # refused; the default image is not.
  cnpg-operator-image-minor =
    let
      got = failedMessages {
        package = operatorPackage;
        instanceName = "cnpg-operator";
        config.image.tag = "1.30.2";
      };
      fine = failedMessages {
        package = operatorPackage;
        instanceName = "cnpg-operator";
        config.image.tag = "1.31.0";
      };
    in
    (says ''image.tag "1.30.2" is not a 1.31 release'' got && fine == [ ])
    || throw "cnpg-operator image refusal: ${builtins.toJSON { inherit got fine; }}";

  # Operator variables the package owns or refuses fail the build; another
  # variable passes.
  cnpg-operator-env-refusals =
    let
      withEnv =
        env:
        cnpg {
          operatorConfig = { inherit env; };
          database = null;
        };
    in
    (
      evalFails (withEnv {
        WATCH_NAMESPACE = "data";
      })
      && evalFails (withEnv {
        INHERITED_ANNOTATIONS = "example.com/*";
      })
      && evalFails (withEnv {
        MANAGE_WEBHOOK_CONFIGURATIONS = "false";
      })
      && evalFails (withEnv {
        KUBERNETES_CLUSTER_DOMAIN = "example.org";
      })
      && !evalFails (withEnv {
        INSTANCES_ROLLOUT_DELAY = "30";
      })
    )
    || throw "cnpg-operator env refusals: one did not fail, or the control failed";

  # The vendored definitions and ClusterRole come from the package's
  # release.
  cnpg-operator-sources-match-release =
    let
      release =
        (operatorPackage {
          scope = {
            instanceName = "cnpg-operator";
            namespaceName = "cnpg-system";
          };
          inherit lib;
          kix = kixlib;
          availability = "none";
        }).meta.version;
      dir = ../../../packages/stable/cnpg-operator;
      stray = builtins.filter (u: !(lib.hasInfix "/v${release}/" u)) (
        sourceUrls (dir + "/crds/sources.txt") ++ sourceUrls (dir + "/rbac/sources.txt")
      );
    in
    stray == [ ] || throw "sources.txt URLs not at ${release}: ${builtins.toJSON stray}";

  # The rendered Cluster: the image, the volumes, no anti-affinity of the
  # operator's, and no PodDisruptionBudgets for a single instance.
  cnpg-cluster-spec =
    let
      one = clusterSpec (cnpg {
        database = null;
        extra = singleNode;
      });
      two = clusterSpec (cnpg {
        database = null;
        clusterConfig.instances = 2;
      });
      inPlace = clusterSpec (cnpg {
        database = null;
        clusterConfig = {
          instances = 2;
          extraSpec.primaryUpdateMethod = "restart";
          extraSpec.smartShutdownTimeout = 60;
        };
      });
    in
    (
      lib.hasPrefix "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:" one.imageName
      && one.instances == 1
      && one.storage.size == "20Gi"
      && one.affinity.enablePodAntiAffinity == false
      && one.enablePDB == false
      && !(one ? topologySpreadConstraints)
      && !(one ? primaryUpdateMethod)
      && two.enablePDB == true
      && two.primaryUpdateMethod == "switchover"
      && inPlace.primaryUpdateMethod == "restart"
      && one.smartShutdownTimeout == 0
      && inPlace.smartShutdownTimeout == 60
      &&
        (builtins.head two.topologySpreadConstraints).labelSelector.matchLabels == {
          "cnpg.io/cluster" = "postgres";
          "cnpg.io/podRole" = "instance";
        }
    )
    || throw "Cluster spec: ${builtins.toJSON { inherit one two; }}";

  # The instances' placement after extraSpec is checked as Kix checks the
  # StatefulSets it renders: at `zone` an extraSpec that empties the spread
  # is refused ([K3077]), and three instances on two zones too ([K1040]).
  # At `node` the required anti-affinity still keeps them apart.
  cnpg-cluster-placement-checked =
    let
      zones = names: {
        cluster.capabilities.multiNode = true;
        cluster.capabilities.availabilityZones = names;
      };
      three = zones [
        "a"
        "b"
        "c"
      ];
      two = zones [
        "a"
        "b"
      ];
      with' =
        extra: clusterConfig:
        cnpg {
          database = null;
          inherit extra clusterConfig;
        };
      emptied = {
        instances = 3;
        extraSpec.topologySpreadConstraints = [ ];
      };
    in
    (
      !evalFails (with' three { instances = 3; })
      && evalFails (with' three emptied)
      && evalFails (with' two { instances = 3; })
      && !evalFails (with' (two // { cluster.availability.default = "node"; }) emptied)
    )
    || throw "cnpg-cluster placement: a loosened spread or an over-full zone built";

  # Another scheduler may not apply the spread, so at `node` three
  # instances may not name one in extraSpec.
  cnpg-cluster-scheduler-checked =
    let
      atNode =
        clusterConfig:
        cnpg {
          database = null;
          extra = {
            cluster.capabilities.multiNode = true;
            cluster.availability.default = "node";
          };
          inherit clusterConfig;
        };
    in
    (
      evalFails (atNode {
        instances = 3;
        extraSpec.schedulerName = "other";
      })
      && !evalFails (atNode {
        instances = 3;
      })
      && !evalFails (atNode {
        instances = 1;
        extraSpec.schedulerName = "other";
      })
    )
    || throw "cnpg-cluster with another scheduler built at node";

  # The operator requests 100m CPU and may burst to one core.
  cnpg-operator-cpu-bursts =
    let
      container =
        builtins.head
          (byName "cnpg-operator" (
            ofKind "Deployment" (
              ms (cnpg {
                database = null;
              })
            )
          )).spec.template.spec.containers;
    in
    (container.resources.requests.cpu == "100m" && container.resources.limits.cpu == "1")
    || throw "cnpg-operator resources: ${builtins.toJSON container.resources}";

  # At `node`, two or more instances get required anti-affinity on the
  # instance labels per host. One instance, and the `pod` and `zone` levels, get none.
  cnpg-cluster-node-level-separates-instances =
    let
      at =
        level: instances:
        (clusterSpec (cnpg {
          database = null;
          clusterConfig.instances = instances;
          extra = {
            cluster.capabilities.multiNode = true;
            cluster.capabilities.availabilityZones = [
              "a"
              "b"
              "c"
            ];
            instances.data.postgres.availability = level;
          };
        })).affinity;
      node = at "node" 3;
      required = node.additionalPodAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution or [ ];
      none = a: !(a ? additionalPodAntiAffinity);
    in
    (
      node.enablePodAntiAffinity == false
      &&
        required == [
          {
            labelSelector.matchLabels = {
              "cnpg.io/cluster" = "postgres";
              "cnpg.io/podRole" = "instance";
            };
            topologyKey = "kubernetes.io/hostname";
          }
        ]
      && none (at "node" 1)
      && none (at "pod" 3)
      && none (at "zone" 3)
    )
    || throw "cnpg-cluster node-level anti-affinity: ${
      builtins.toJSON {
        inherit node;
        one = at "node" 1;
        pod = at "pod" 3;
        zone = at "zone" 3;
      }
    }";

  # cnpg-cluster's assertions, one message each, and none for the defaults.
  cnpg-cluster-refusals =
    let
      longName = "a" + lib.concatStrings (lib.replicate 50 "b");
      named = failedMessages {
        package = clusterPackage;
        instanceName = longName;
      };
      latest = failedMessages {
        package = clusterPackage;
        instanceName = "postgres";
        config.image.tag = "latest";
      };
      podMonitor = failedMessages {
        package = clusterPackage;
        instanceName = "postgres";
        config.extraSpec.monitoring.enablePodMonitor = true;
      };
      fine = failedMessages {
        package = clusterPackage;
        instanceName = "postgres";
        config.extraSpec.postgresql.parameters.max_connections = "50";
      };
    in
    (
      says "CloudNativePG requires a Cluster name of at most 50 characters" named
      && says ''image.tag "latest" does not start with a PostgreSQL version'' latest
      && says "extraSpec sets monitoring.enablePodMonitor" podMonitor
      && fine == [ ]
    )
    || throw "cnpg-cluster refusals: ${
      builtins.toJSON {
        inherit
          named
          latest
          podMonitor
          fine
          ;
      }
    }";

  # extraSpec cannot set a path the package sets; another path passes.
  # The record carries the PostgreSQL version the image tag names. A tag
  # without one fails the build through the assertion on the tag.
  cnpg-cluster-reports-postgres-version =
    let
      record = byName "postgres" (
        ofKind "PackageInstance" (
          ms (cnpg {
            database = null;
          })
        )
      );
      latest = cnpg {
        database = null;
        clusterConfig.image.tag = "latest";
      };
    in
    ((record.spec.version or null) == "18.7" && evalFails latest)
    || throw "record version: ${builtins.toJSON (record.spec.version or null)}";

  cnpg-cluster-extra-spec-locks =
    (
      evalFails (cnpg {
        database = null;
        clusterConfig.extraSpec.instances = 3;
      })
      && evalFails (cnpg {
        database = null;
        clusterConfig.extraSpec.affinity.enablePodAntiAffinity = true;
      })
      && evalFails (cnpg {
        database = null;
        clusterConfig.extraSpec.imageCatalogRef.name = "catalog";
      })
      && !evalFails (cnpg {
        database = null;
        clusterConfig.extraSpec.affinity.nodeSelector."example.com/db" = "true";
      })
    )
    || throw "cnpg-cluster extraSpec locks: a locked path passed, or the control failed";

  # With a `superuserPassword` dependency the Cluster names that Secret and
  # waits for it, and extraSpec cannot set the same fields. A Secret without
  # `username` is refused. Without the dependency the fields stay unset.
  cnpg-cluster-superuser-password =
    let
      withSecret =
        {
          keys ? [
            "username"
            "password"
          ],
          extraSpec ? { },
        }:
        cnpg {
          database = null;
          clusterConfig = { inherit extraSpec; };
          extra =
            { ref, ... }:
            {
              instances.data = {
                postgres.deps.superuserPassword = ref.data.postgres-login;
                postgres-login = {
                  package = secretPackage;
                  config = {
                    source = ./cnpg.nix;
                    inherit keys;
                  };
                };
              };
            };
        };
      built = withSecret { };
      cluster = byName "postgres" (ofKind "Cluster" (ms built));
      plain = clusterSpec (cnpg {
        database = null;
      });
    in
    (
      cluster.spec.enableSuperuserAccess
      && cluster.spec.superuserSecret.name == "postgres-login"
      && lib.hasInfix (hashOf built.instances.data.postgres-login.raw.root) (dependsOn cluster)
      && !(plain ? enableSuperuserAccess)
      && !(plain ? superuserSecret)
      && evalFails (withSecret {
        keys = [ "password" ];
      })
      && evalFails (withSecret {
        extraSpec.enableSuperuserAccess = false;
      })
    )
    || throw "cnpg-cluster superuser password: ${builtins.toJSON { inherit cluster plain; }}";

  # The role, its basic-auth password Secret, and the Database live in the
  # cluster's namespace; the role owns the database; the extensions reach
  # the Database.
  cnpg-database-resources =
    let
      all = ms (cnpg {
        database = {
          user = "app_user";
          extensions = [
            "citext"
            {
              name = "vector";
              minVersion = "0.8";
            }
          ];
          extensionVersions.vector = "0.8.0";
        };
      });
      role = byName "data-app-db" (ofKind "DatabaseRole" all);
      database = byName "data-app-db" (ofKind "Database" all);
      secret = byName role.spec.passwordSecret.name (ofKind "Secret" all);
      credentials = byName "app-db-credentials" (ofKind "Secret" all);
    in
    (
      role.spec == {
        cluster.name = "postgres";
        name = "app_user";
        login = true;
        passwordSecret.name = "data-app-db-role";
      }
      &&
        database.spec == {
          cluster.name = "postgres";
          name = "app-db";
          owner = "app_user";
          extensions = [
            {
              name = "citext";
              ensure = "present";
            }
            {
              name = "vector";
              version = "0.8.0";
              ensure = "present";
            }
          ];
        }
      && secret.type == "kubernetes.io/basic-auth"
      && secret.stringData.username == "app_user"
      && credentials.metadata.namespace == "data"
      && credentials.stringData.host == "postgres-rw.data.svc.cluster.local"
    )
    || throw "cnpg-database resources: ${builtins.toJSON { inherit role database secret; }}";

  # The removed `password`, `passwordSource`, and `passwordHash` options
  # fail the build, and so does a database with no `password` dependency.
  # A packages.secret with a SOPS source fills both Secrets from that file
  # at deploy.
  cnpg-database-password-refused =
    let
      secretIn = name: byName name (ofKind "Secret" (ms (cnpg { })));
      fromSops =
        name:
        let
          secret = secretIn name;
        in
        secret.metadata.annotations ? ${kixKeys.sopsSource} && !(secret.stringData or { } ? password);
    in
    (
      evalFails (cnpg {
        database.password = "pw";
      })
      && evalFails (cnpg {
        database = {
          passwordSource = ./cnpg.nix;
          passwordHash = "hash";
        };
      })
      && evalFails (cnpg {
        password = null;
      })
      && fromSops "app-db-credentials"
      && fromSops "data-app-db-role"
    )
    || throw "cnpg-database password: ${builtins.toJSON (secretIn "app-db-credentials")}";

  # A password from a secret-ref holding `username` and `password` is the
  # credentials Secret. The package renders no Secret of its own, and the
  # role reads its password from the basic-auth Secret
  # `<namespace>-<instance>-role` in the cluster's namespace, which the site
  # writes. A secret-ref without `username` fails.
  cnpg-database-password-secret-ref =
    let
      withRef =
        keys:
        cnpg {
          password = {
            package = secretRefPackage;
            config = { inherit keys; };
          };
        };
      cluster = withRef [
        "username"
        "password"
      ];
      all = ms cluster;
      secrets = map (m: m.metadata.name) (
        builtins.filter (m: m.metadata.namespace == "data") (ofKind "Secret" all)
      );
      imported = builtins.filter (m: m.metadata.annotations.${kixKeys.importKind} or null == "Secret") (
        ofKind "PackageInstance" all
      );
      roleSecret = lib.findFirst (
        m: m.metadata.annotations.${kixKeys.importName} == "data-app-db-role"
      ) null imported;
      role = byName "data-app-db" (ofKind "DatabaseRole" all);
      credentialsName = builtins.unsafeDiscardStringContext cluster.instances.data.app-db.raw.root.out.credentials.out.name;
    in
    (
      role.spec.passwordSecret.name == "data-app-db-role"
      && roleSecret != null
      && roleSecret.metadata.annotations.${kixKeys.secretType} == "kubernetes.io/basic-auth"
      && roleSecret.metadata.annotations.${kixKeys.importSecretKeys} == "username,password"
      && credentialsName == "app-db-password"
      && !(builtins.elem "app-db-credentials" secrets)
      && !(builtins.elem "data-app-db-role" secrets)
      && evalFails (withRef [ "password" ])
    )
    || throw "cnpg-database secret-ref password: ${
      builtins.toJSON {
        inherit secrets credentialsName;
        roleSecret = if roleSecret == null then null else roleSecret.metadata.annotations;
      }
    }";

  # The owner of the database that the cluster creates at bootstrap needs no
  # `password` dependency in the cluster's namespace: the credentials are the
  # Secret that CloudNativePG gives that role, and neither a Secret nor a
  # DatabaseRole renders. Any other user, and any other namespace, needs one.
  # With one, the owner is refused while the cluster uses the Secret that the
  # operator writes, and accepted when both read the role's Secret.
  cnpg-database-bootstrap-owner =
    let
      databaseOf =
        args:
        let
          cluster = cnpg (args // { password = null; });
          all = ms cluster;
        in
        {
          roles = ofKind "DatabaseRole" all;
          owner = (byName "data-app-db" (ofKind "Database" all)).spec.owner;
          credentials = builtins.unsafeDiscardStringContext cluster.instances.data.app-db.raw.root.out.credentials.out.name;
          secrets = map (m: m.metadata.name) (
            builtins.filter (m: m.metadata.namespace == "data") (ofKind "Secret" all)
          );
        };
      owner = {
        database = "app";
        user = "app";
      };
      defaultOwner = databaseOf { database = owner; };
      namedOwner = databaseOf {
        clusterConfig.extraSpec.bootstrap.initdb = {
          database = "orders";
          owner = "shop";
          secret.name = "shop-login";
        };
        database = {
          database = "orders";
          user = "shop";
        };
      };
      elsewhere = cnpg {
        extra =
          { ref, ... }:
          {
            instances.shop.shop-db = {
              package = databasePackage;
              deps.postgres = ref.data.postgres;
              config = owner;
            };
          };
      };
      sharedSecret = cnpg {
        clusterConfig.extraSpec.bootstrap.initdb.secret.name = "data-app-db-role";
        database = owner;
      };
    in
    (
      defaultOwner == {
        roles = [ ];
        owner = "app";
        credentials = "postgres-app";
        secrets = [ ];
      }
      &&
        namedOwner == {
          roles = [ ];
          owner = "shop";
          credentials = "shop-login";
          secrets = [ ];
        }
      && evalFails elsewhere
      && evalFails (cnpg {
        database = owner;
      })
      && !(evalFails sharedSecret)
    )
    || throw "cnpg-database bootstrap owner: ${builtins.toJSON { inherit defaultOwner namedOwner; }}";

  # cnpg-cluster publishes the database that the operator creates with the
  # Cluster, with the operator's defaults, and null when it creates none.
  cnpg-cluster-application-database =
    let
      applicationOf =
        extraSpec:
        (cnpg {
          database = null;
          clusterConfig = { inherit extraSpec; };
        }).instances.data.postgres.raw.root.out.application;
      found = map applicationOf [
        { }
        { bootstrap.initdb.database = "orders"; }
        {
          bootstrap.recovery = {
            source = "old";
            owner = "shop";
          };
        }
        {
          bootstrap.pg_basebackup.source = "primary";
          replica = {
            enabled = true;
            source = "primary";
          };
        }
        {
          bootstrap.pg_basebackup.source = "primary";
          replica = {
            primary = "other";
            source = "other";
          };
        }
      ];
      monolith =
        (imported {
          importConfig = {
            type = "monolith";
            databases = [ "*" ];
            user = "postgres";
            sslMode = "require";
          };
          extraSpec = { };
        }).instances.data.postgres.raw.root.out.application;
    in
    (
      found == [
        {
          database = "app";
          owner = "app";
          secretName = "postgres-app";
        }
        {
          database = "orders";
          owner = "orders";
          secretName = "postgres-app";
        }
        {
          database = "app";
          owner = "shop";
          secretName = "postgres-app";
        }
        null
        null
      ]
      && monolith == null
    )
    || throw "cnpg-cluster application database: ${builtins.toJSON { inherit found monolith; }}";

  # A name listed twice, as when a consumer's deps.database.config.extensions
  # repeats one of the instance's, renders once, with the version from
  # extensionVersions, which out.extensions publishes too. An exact version
  # on a request, which is no option, ranges that no version satisfies, and a
  # version for an extension nobody requests fail.
  cnpg-database-extensions-merge =
    let
      clusterWith =
        database:
        cnpg {
          inherit database;
        };
      databaseWith = database: byName "data-app-db" (ofKind "Database" (ms (clusterWith database)));
      requests = [
        "citext"
        "citext"
        {
          name = "vector";
          minVersion = "0.5";
        }
        {
          name = "vector";
          belowVersion = "1";
        }
      ];
      merged = databaseWith {
        extensions = requests;
        extensionVersions.vector = "0.8.0";
      };
      out = (clusterWith { extensions = requests; }).instances.data.app-db.raw.root.out;
      messages =
        config:
        failedMessages {
          package = databasePackage;
          instanceName = "app-db";
          inherit config;
        };
      empty = messages {
        extensions = [
          {
            name = "vector";
            minVersion = "1";
            source = "app a";
          }
          {
            name = "vector";
            belowVersion = "0.9";
            source = "app b";
          }
        ];
      };
      malformed = messages {
        extensions = [
          {
            name = "vector";
            minVersion = "0.8.0-rc1";
          }
        ];
      };
      unrequested = messages { extensionVersions.vector = "0.8.0"; };
      outside = messages {
        extensions = [
          {
            name = "vector";
            belowVersion = "0.8";
          }
        ];
        extensionVersions.vector = "0.8.0";
      };
    in
    (
      merged.spec.extensions == [
        {
          name = "citext";
          ensure = "present";
        }
        {
          name = "vector";
          version = "0.8.0";
          ensure = "present";
        }
      ]
      &&
        out.extensions == [
          "citext"
          "vector"
        ]
      && lib.any (lib.hasInfix "extension vector has conflicting version bounds that no version can satisfy: at least 1 and below 0.9 (app a; app b).") empty
      && lib.any (lib.hasInfix "minVersion = \"0.8.0-rc1\"") malformed
      && lib.any (lib.hasInfix "extensionVersions includes extensions not requested in extensions or by any connected application: vector.") unrequested
      && lib.any (lib.hasInfix "provides extension vector version 0.8.0, which is outside the required range: below 0.8.") outside
      && evalFails (clusterWith {
        extensions = [
          {
            name = "vector";
            version = "0.8.0";
          }
        ];
      })
      # extensionVersions takes only dot-separated numbers.
      && evalFails (clusterWith {
        extensions = [ "vector" ];
        extensionVersions.vector = "0.8.0-rc1";
      })
      && !evalFails (clusterWith {
        extensions = [ "vector" ];
        extensionVersions.vector = "0.8.0";
      })
    )
    || throw "cnpg-database extensions merge: ${
      builtins.toJSON {
        inherit
          empty
          malformed
          unrequested
          outside
          ;
        spec = merged.spec;
      }
    }";

  # An extension image renders into the Cluster's spec.postgresql.extensions
  # pinned by digest, its version reaches out.extensions, the Database
  # (through a pooler too), and the cnpg-database's out.extensions, and a
  # consumer's range is checked against it.
  cnpg-cluster-extension-images =
    let
      pgvector = {
        name = "pgvector";
        image = {
          repository = "ghcr.io/cloudnative-pg/pgvector";
          tag = "0.8.5-18-trixie";
          digest = "sha256:dcf7f7ebc7f11a5c21cdbad66dfc52b91c6beed8287ae18ff683fdca53729aa2";
        };
        provides.vector = "0.8.5";
      };
      cluster = cnpg {
        clusterConfig.extensions = [ pgvector ];
        database.extensions = [
          {
            name = "vector";
            minVersion = "0.8";
          }
        ];
      };
      spec = clusterSpec cluster;
      database = byName "data-app-db" (ofKind "Database" (ms cluster));
      clusterOut = cluster.instances.data.postgres.raw.root.out;
      dbOut = cluster.instances.data.app-db.raw.root.out;
      consumer =
        range:
        map (a: a.message) (
          builtins.filter (a: !a.assertion) (
            (kixlib.contracts.postgresDatabase.helpers.requestExtensions [
              ({ name = "vector"; } // range)
            ]).assertions
              { out = dbOut; }
          )
        );
      restated = failedMessagesWith {
        package = databasePackage;
        config = {
          extensions = [ "vector" ];
          extensionVersions.vector = "0.8.5";
        };
        deps.postgres.out.extensions = clusterOut.extensions;
      };
    in
    (
      spec.postgresql.extensions == [
        {
          name = "pgvector";
          image = {
            reference = "ghcr.io/cloudnative-pg/pgvector:0.8.5-18-trixie@sha256:dcf7f7ebc7f11a5c21cdbad66dfc52b91c6beed8287ae18ff683fdca53729aa2";
            pullPolicy = "IfNotPresent";
          };
        }
      ]
      &&
        clusterOut.extensions == [
          {
            name = "vector";
            version = "0.8.5";
          }
        ]
      && builtins.length clusterOut.extraImages == 2
      &&
        database.spec.extensions == [
          {
            name = "vector";
            version = "0.8.5";
            ensure = "present";
          }
        ]
      &&
        dbOut.extensions == [
          {
            name = "vector";
            version = "0.8.5";
          }
        ]
      && consumer { minVersion = "0.8"; } == [ ]
      &&
        says "extension vector version 0.8.5, which is outside the required range: below 0.8.5."
          (consumer {
            belowVersion = "0.8.5";
          })
      && says "extensionVersions cannot set vector because extensions on cnpg-cluster already sets the version" restated
      &&
        says "provides extension vector version 0.8.5, which is outside the required range: below 0.8."
          (failedMessagesWith {
            package = databasePackage;
            config.extensions = [
              {
                name = "vector";
                belowVersion = "0.8";
              }
            ];
            deps.postgres.out.extensions = clusterOut.extensions;
          })
    )
    || throw "cnpg-cluster extension images: ${
      builtins.toJSON {
        inherit spec restated;
        database = database.spec;
      }
    }";

  # Extension images need PostgreSQL 18 and Kubernetes image volumes. The
  # build refuses an older PostgreSQL and a k8sVersion before 1.33, warns on
  # 1.33 and 1.34, and says nothing when k8sVersion is unset or 1.35 and
  # newer. extraSpec cannot set postgresql.extensions beside them.
  cnpg-cluster-extension-images-refusals =
    let
      extension = {
        name = "pgvector";
        image = {
          repository = "ghcr.io/cloudnative-pg/pgvector";
          tag = "0.8.5-18-trixie";
        };
        provides.vector = "0.8.5";
      };
      with18 = {
        extensions = [ extension ];
      };
      diagnostics =
        kind: config: k8sVersion:
        map (a: a.message) (
          builtins.filter (a: !(a.assertion or false)) (
            failedOf kind {
              package = clusterPackage;
              inherit config;
              clusterConfig = lib.optionalAttrs (k8sVersion != null) { inherit k8sVersion; };
            }
          )
        );
      refusals = diagnostics "assertions";
      warnings = diagnostics "warnings";
      pg17 = refusals (
        with18
        // {
          image = {
            tag = "17.9-standard-trixie";
            digest = null;
          };
        }
      ) null;
    in
    (
      says "extensions on this Cluster requires PostgreSQL 18 or newer" pg17
      && says "for image volumes, but k8sVersion is 1.32" (refusals with18 "1.32")
      && refusals with18 "1.33" == [ ]
      && says "On Kubernetes 1.34" (warnings with18 "1.34")
      && says "ImageVolume feature gate" (warnings with18 "1.34")
      && warnings with18 "1.35" == [ ]
      && warnings with18 null == [ ]
      && refusals with18 null == [ ]
      && refusals { } "1.30" == [ ]
      && says "extensions uses name pgvector on more than one entry" (
        refusals {
          extensions = [
            extension
            extension
          ];
        } null
      )
      && says "More than one entry in extensions lists vector in provides." (
        refusals {
          extensions = [
            extension
            (extension // { name = "pgvector-copy"; })
          ];
        } null
      )
      && says "pgvector.ld_library_path" (
        refusals {
          extensions = [ (extension // { ld_library_path = [ "../lib" ]; }) ];
        } null
      )
      && says "at most 59 characters" (
        refusals {
          extensions = [ (extension // { name = lib.fixedWidthString 60 "a" ""; }) ];
        } null
      )
      && evalFails (cnpg {
        database = null;
        clusterConfig = with18 // {
          extraSpec.postgresql.extensions = [ { name = "other"; } ];
        };
      })
    )
    || throw "cnpg-cluster extension image refusals: ${builtins.toJSON { inherit pg17; }}";

  # One image can provide several extensions, and the CloudNativePG path
  # fields and env pass through to the Cluster unchanged.
  cnpg-cluster-extension-image-provides =
    let
      cluster = cnpg {
        database = null;
        clusterConfig.extensions = [
          {
            name = "bundle";
            image = {
              repository = "example.com/bundle";
              tag = "1-18";
            };
            provides = {
              pg_graphql = "1.5.11";
              pg_net = "0.14.0";
            };
            ld_library_path = [ "lib" ];
            env = [
              {
                name = "BUNDLE_HOME";
                value = "\${image_root}/share";
              }
            ];
          }
        ];
      };
      rendered = lib.head (clusterSpec cluster).postgresql.extensions;
      clusterOut = cluster.instances.data.postgres.raw.root.out;
    in
    (
      rendered.ld_library_path == [ "lib" ]
      &&
        rendered.env == [
          {
            name = "BUNDLE_HOME";
            value = "\${image_root}/share";
          }
        ]
      && !(rendered ? dynamic_library_path)
      && !(rendered ? provides)
      &&
        clusterOut.extensions == [
          {
            name = "pg_graphql";
            version = "1.5.11";
          }
          {
            name = "pg_net";
            version = "0.14.0";
          }
        ]
    )
    || throw "cnpg-cluster extension image provides: ${builtins.toJSON { inherit rendered; }}";

  # Two instances that name one role or one database of a cluster are refused.
  cnpg-database-one-instance-per-name =
    let
      withSecond =
        config:
        cnpg {
          extra =
            { ref, ... }:
            {
              instances.shop = {
                app-db = {
                  package = databasePackage;
                  deps.postgres = ref.data.postgres;
                  deps.password = ref.shop.app-db-password;
                  inherit config;
                };
                app-db-password = {
                  package = secretPackage;
                  config = {
                    source = ./cnpg.nix;
                    keys = [ "password" ];
                  };
                };
              };
            };
        };
    in
    (
      evalFails (withSecond {
        user = "shop";
      })
      && evalFails (withSecond {
        database = "shop";
      })
      && !evalFails (withSecond {
        user = "shop";
        database = "shop";
      })
    )
    || throw "cnpg-database: two instances for one role or database were accepted";

  # The password checks of cnpg-database, and the reserved role and
  # database names.
  cnpg-database-refusals =
    let
      reserved = failedMessages {
        package = databasePackage;
        instanceName = "app-db";
        config.user = "pg_app";
      };
      reservedDatabase = failedMessages {
        package = databasePackage;
        instanceName = "app-db";
        config.database = "template1";
      };
      # The database defaults to the instance name.
      reservedByName = failedMessages {
        package = databasePackage;
        instanceName = "postgres";
        config.user = "app";
      };
      fine = failedMessages {
        package = databasePackage;
        instanceName = "app-db";
        config.user = "app";
      };
    in
    (
      says ''user "pg_app" is reserved by CloudNativePG'' reserved
      && says ''database "template1" is reserved by PostgreSQL'' reservedDatabase
      && says ''database "postgres" is reserved by PostgreSQL'' reservedByName
      && fine == [ ]
      && evalFails (cnpg {
        password = null;
      })
      && evalFails (cnpg {
        database.password = "password";
      })
      && evalFails (cnpg {
        database.passwordSource = ./cnpg.nix;
      })
      && !evalFails (cnpg { })
    )
    || throw "cnpg-database refusals: ${
      builtins.toJSON {
        inherit
          reserved
          reservedDatabase
          reservedByName
          fine
          ;
      }
    }";

  # A cnpg-database on a stackgres-cluster is refused; the same database on
  # a cnpg-cluster (cnpg-database-resources) evaluates.
  cnpg-database-refuses-other-postgres = evalFails (mkCluster [
    (
      { ref, ... }:
      {
        instances.cnpg-system.cnpg-operator.package = operatorPackage;
        instances.stackgres-system.stackgres-operator.package = stackgresOperatorPackage;
        instances.data = {
          postgres.package = stackgresClusterPackage;
          app-db = {
            package = databasePackage;
            deps.password = ref.data.app-db-password;
          };
          app-db-password = sopsPassword;
        };
      }
    )
  ]);

  # With `backup` set: the Cluster enables the plugin as its WAL archiver
  # and names the ObjectStore, the ObjectStore takes its credentials from
  # the storageCredentials Secret, the ScheduledBackup uses the plugin, the
  # Cluster waits for the plugin Deployment, and the ScheduledBackup for the
  # operator's webhook check. A world egress policy selects the instance
  # pods (the test enforcer renders no intent rules, so the port is not
  # visible here).
  cnpg-cluster-backup-resources =
    let
      cluster = backups {
        backup = {
          destinationPath = "s3://backups/pg";
          schedule = "@daily";
          retention = "30d";
          credentialKeys.region = "region";
          extraSpec.configuration.endpointURL = "https://s3.example.com:9000";
        };
        credentials = {
          accessKeyId = "id";
          secretAccessKey = "key";
          region = "eu-west-1";
        };
        modules = [ netpolOn ];
      };
      all = ms cluster;
      spec = clusterSpec cluster;
      store = byName "postgres-backup" (ofKind "ObjectStore" all);
      scheduled = byName "postgres" (ofKind "ScheduledBackup" all);
      egress = byName "postgres-backup-egress" (ofKind "CiliumNetworkPolicy" all);
      pluginHash = hashOf cluster.instances.cnpg-system.cnpg-barman-cloud.raw.deployment;
      checkHash = hashOf cluster.instances.cnpg-system.cnpg-operator.raw.webhookCheck;
      postgres = byName "postgres" (ofKind "Cluster" all);
    in
    (
      spec.plugins == [
        {
          name = "barman-cloud.cloudnative-pg.io";
          isWALArchiver = true;
          parameters = {
            barmanObjectName = "postgres-backup";
            serverName = "data-postgres";
          };
        }
      ]
      &&
        store.spec == {
          configuration = {
            destinationPath = "s3://backups/pg";
            endpointURL = "https://s3.example.com:9000";
            wal.compression = "lz4";
            data.compression = "lz4";
            s3Credentials = {
              accessKeyId = {
                name = "s3-credentials";
                key = "accessKeyId";
              };
              secretAccessKey = {
                name = "s3-credentials";
                key = "secretAccessKey";
              };
              region = {
                name = "s3-credentials";
                key = "region";
              };
            };
          };
          retentionPolicy = "30d";
        }
      &&
        scheduled.spec == {
          cluster.name = "postgres";
          schedule = "@daily";
          method = "plugin";
          pluginConfiguration.name = "barman-cloud.cloudnative-pg.io";
          backupOwnerReference = "self";
          immediate = true;
        }
      && lib.hasInfix pluginHash (dependsOn postgres)
      && lib.hasInfix checkHash (dependsOn scheduled)
      &&
        egress.spec.endpointSelector.matchLabels == {
          "cnpg.io/cluster" = "postgres";
          "cnpg.io/podRole" = "instance";
        }
      && builtins.any (
        r: (r.stubRule or null) == "intent-egress" && r.to == "world" && map (p: p.port) r.ports == [ 9000 ]
      ) egress.spec.egress
    )
    || throw "backup resources: ${
      builtins.toJSON {
        inherit (spec) plugins;
        store = store.spec or null;
        scheduled = scheduled.spec or null;
        egress = egress.spec or null;
      }
    }";

  # backup.extraSpec replaces the default lz4 compression of WAL segments
  # and base backups.
  cnpg-cluster-backup-compression-override =
    let
      cluster = backups {
        backup = {
          destinationPath = "s3://backups/pg";
          schedule = "@daily";
          extraSpec.configuration = {
            wal.compression = "zstd";
            data.compression = "gzip";
          };
        };
        credentials = {
          accessKeyId = "id";
          secretAccessKey = "key";
        };
      };
      store = byName "postgres-backup" (ofKind "ObjectStore" (ms cluster));
    in
    (
      store.spec.configuration.wal == {
        compression = "zstd";
      }
      && store.spec.configuration.data == { compression = "gzip"; }
    )
    || throw "backup compression override: ${builtins.toJSON (store.spec.configuration or null)}";

  # Without `backup` the Cluster has no plugin entry and the package builds
  # no ObjectStore or ScheduledBackup, even with the plugin and a
  # storageCredentials Secret in the cluster; `extraSpec.plugins` then
  # passes through.
  cnpg-cluster-backup-off =
    let
      all = ms (backups {
        backup = null;
        clusterExtraSpec.plugins = [ { name = "example.com"; } ];
      });
    in
    (
      (clusterSpec (backups {
        backup = null;
      })) ? plugins == false
      && ofKind "ObjectStore" all == [ ]
      && ofKind "ScheduledBackup" all == [ ]
      && (byName "postgres" (ofKind "Cluster" all)).spec.plugins == [ { name = "example.com"; } ]
    )
    || throw "backup off: an ObjectStore, ScheduledBackup, or plugin entry was rendered";

  # `backup` without the plugin, without the credentials, or with a
  # credentials Secret that lacks a key is refused; the same cluster with
  # all three evaluates.
  cnpg-cluster-backup-needs-deps =
    (
      evalFails (backups {
        plugin = false;
      })
      && evalFails (backups {
        credentials = null;
      })
      && evalFails (backups {
        credentials.accessKeyId = "id";
      })
      && evalFails (backups {
        backup = {
          destinationPath = "s3://backups/pg";
          credentialKeys.region = "region";
        };
      })
      && !evalFails (backups { })
    )
    || throw "backup dependencies: a missing dependency or key passed, or the control failed";

  # `restore` creates the Cluster from the backup store: bootstrap.recovery
  # names an external cluster that reads the same ObjectStore under the
  # source's serverName, with the target time when one is set. extraSpec
  # can add to the recovery target but cannot change the source.
  cnpg-cluster-restore =
    let
      restored =
        restore:
        clusterSpec (backups {
          backup = {
            destinationPath = "s3://backups/pg";
            serverName = "data-postgres-2";
          };
          clusterExtraSpec = { };
          modules = [ { instances.data.postgres.config = { inherit restore; }; } ];
        });
      latest = restored { serverName = "data-postgres"; };
      timed = restored {
        serverName = "data-postgres";
        targetTime = "2026-12-23T10:00:00Z";
      };
    in
    (
      latest.bootstrap == {
        recovery.source = "restore-source";
      }
      &&
        latest.externalClusters == [
          {
            name = "restore-source";
            plugin = {
              name = "barman-cloud.cloudnative-pg.io";
              parameters = {
                barmanObjectName = "postgres-backup";
                serverName = "data-postgres";
              };
            };
          }
        ]
      && (builtins.head latest.plugins).parameters.serverName == "data-postgres-2"
      &&
        timed.bootstrap.recovery.recoveryTarget == {
          targetTime = "2026-12-23T10:00:00Z";
        }
    )
    || throw "restore: ${builtins.toJSON { inherit latest timed; }}";

  # `restore` without `backup`, beside `import`, beside an extraSpec
  # bootstrap, or reading the folder the Cluster archives into is refused;
  # extraSpec cannot replace the source. The control evaluates.
  cnpg-cluster-restore-refusals =
    let
      restoreCfg = {
        restore.serverName = "data-old";
      };
      messages =
        config:
        failedMessages {
          package = clusterPackage;
          instanceName = "postgres";
          config = {
            backup.destinationPath = "s3://backups/pg";
          }
          // config;
        };
      withRestore =
        clusterExtraSpec:
        backups {
          inherit clusterExtraSpec;
          modules = [ { instances.data.postgres.config = restoreCfg; } ];
        };
    in
    (
      says "backup is null" (failedMessages {
        package = clusterPackage;
        instanceName = "postgres";
        config = restoreCfg;
      })
      && says "restore and import are both set" (
        messages (
          restoreCfg
          // {
            import = {
              databases = [ "app" ];
              user = "app";
            };
          }
        )
      )
      && says "extraSpec sets bootstrap.initdb while restore is set" (
        messages (restoreCfg // { extraSpec.bootstrap.initdb.database = "app"; })
      )
      && says "restore.serverName is \"data-postgres\", the folder this Cluster archives into" (messages {
        restore.serverName = "data-postgres";
      })
      && messages restoreCfg == [ ]
      && evalFails (withRestore {
        bootstrap.recovery.source = "elsewhere";
      })
      && evalFails (withRestore {
        externalClusters = [ ];
      })
      && !evalFails (withRestore {
        bootstrap.recovery.recoveryTarget.exclusive = true;
      })
    )
    || throw "restore refusals: a refusal is missing, or the control failed";

  # With an AWS role in storageCredentials on EKS, the ObjectStore inherits
  # the role (`inheritFromIAMRole`) and reads no Secret, and the Cluster's
  # `serviceAccountTemplate` carries the IRSA annotation and the
  # `kix.run/cloud-identity` record for the ServiceAccount the operator
  # creates. AWS gives no pod label, so `inheritedMetadata` stays unset.
  cnpg-cluster-cloud-identity-irsa =
    let
      cluster = withRole { };
      all = ms cluster;
      spec = clusterSpec cluster;
      store = byName "postgres-backup" (ofKind "ObjectStore" all);
      annotations = spec.serviceAccountTemplate.metadata.annotations;
    in
    (
      store.spec.configuration.s3Credentials == {
        inheritFromIAMRole = true;
      }
      && annotations."eks.amazonaws.com/role-arn" == roleArn
      &&
        identityRecord annotations == {
          mechanism = "irsa";
          aws.roleArn = roleArn;
        }
      && !(spec ? inheritedMetadata)
    )
    || throw "irsa: ${
      builtins.toJSON {
        store = store.spec or null;
        inherit (spec) serviceAccountTemplate;
      }
    }";

  # With EKS Pod Identity the association lives in AWS, so the template
  # carries only the record, and the ObjectStore still inherits the role.
  cnpg-cluster-cloud-identity-pod-identity =
    let
      cluster = withRole { cluster.flavor.eks.cloudIdentity = "pod-identity"; };
      annotations = (clusterSpec cluster).serviceAccountTemplate.metadata.annotations;
      store = byName "postgres-backup" (ofKind "ObjectStore" (ms cluster));
    in
    (
      builtins.attrNames annotations == [ kixKeys.cloudIdentity ]
      && (identityRecord annotations).mechanism == "eks-pod-identity"
      && store.spec.configuration.s3Credentials == { inheritFromIAMRole = true; }
    )
    || throw "pod identity: ${builtins.toJSON annotations}";

  # A Secret in storageCredentials on EKS keeps the access keys in the
  # ObjectStore and leaves the operator's ServiceAccount alone.
  cnpg-cluster-cloud-identity-secret-fallback =
    let
      cluster = backups { modules = [ (flavor "eks") ]; };
      store = byName "postgres-backup" (ofKind "ObjectStore" (ms cluster));
    in
    (
      store.spec.configuration.s3Credentials.accessKeyId == {
        name = "s3-credentials";
        key = "accessKeyId";
      }
      && !(clusterSpec cluster ? serviceAccountTemplate)
    )
    || throw "secret fallback: ${builtins.toJSON (store.spec or null)}";

  # A role is refused without `backup`, for another cloud than S3's, on a
  # cluster with no cloud identity provider, beside
  # `backup.credentialKeys`, which only a Secret reads, and beside
  # `extraSpec.serviceAccountName`, which stops the operator creating the
  # ServiceAccount that would carry it. Each refusal has a passing control.
  cnpg-cluster-cloud-identity-refusals =
    (
      evalFails (withRole {
        extra.backup = null;
      })
      && evalFails (withRole {
        identity = ci.gcp { };
      })
      && evalFails (withRole {
        flavorName = "gke";
        identity = ci.gcp { };
      })
      && evalFails (withRole {
        flavorName = "kubeadm";
      })
      && evalFails (withRole {
        extra.backup = {
          destinationPath = "s3://backups/pg";
          credentialKeys.region = "region";
        };
      })
      && evalFails (withRole {
        extra.clusterExtraSpec.serviceAccountName = "pg-backup";
      })
      && !evalFails (withRole { })
      && !evalFails (backups {
        backup = null;
      })
      && !evalFails (backups {
        clusterExtraSpec.serviceAccountName = "pg-backup";
      })
    )
    || throw "cloud identity refusals: a refusal passed, or a control failed";

  # The Cluster's extraSpec cannot set the annotation the identity writes,
  # and its other ServiceAccount annotations merge beside it.
  cnpg-cluster-cloud-identity-extra-spec =
    let
      extraAnnotations = annotations: {
        extra.clusterExtraSpec.serviceAccountTemplate.metadata = { inherit annotations; };
      };
      annotations =
        (clusterSpec (
          withRole (extraAnnotations {
            "eks.amazonaws.com/sts-regional-endpoints" = "true";
          })
        )).serviceAccountTemplate.metadata.annotations;
    in
    (
      evalFails (
        withRole (extraAnnotations {
          "eks.amazonaws.com/role-arn" = "arn:aws:iam::111122223333:role/other";
        })
      )
      && annotations."eks.amazonaws.com/sts-regional-endpoints" == "true"
      && annotations."eks.amazonaws.com/role-arn" == roleArn
    )
    || throw "cloud identity extraSpec: ${builtins.toJSON annotations}";

  # backup.extraSpec cannot set the paths the package writes, and the
  # Cluster's extraSpec cannot set `plugins` or `backup.barmanObjectStore`
  # while backups are on; other paths, and barmanObjectStore without
  # `backup`, pass.
  cnpg-cluster-backup-extra-spec-locks =
    let
      withExtra =
        extraSpec:
        backups {
          backup = {
            destinationPath = "s3://backups/pg";
            inherit extraSpec;
          };
        };
    in
    (
      evalFails (withExtra {
        configuration.destinationPath = "s3://other";
      })
      && evalFails (withExtra {
        configuration.s3Credentials.inheritFromIAMRole = true;
      })
      && evalFails (withExtra {
        retentionPolicy = "7d";
      })
      && evalFails (backups {
        clusterExtraSpec.plugins = [ ];
      })
      && evalFails (backups {
        clusterExtraSpec.backup.barmanObjectStore.destinationPath = "s3://other";
      })
      && !evalFails (backups {
        backup = null;
        clusterExtraSpec.backup.barmanObjectStore.destinationPath = "s3://other";
      })
      && !evalFails (backups {
        clusterExtraSpec.backup.target = "primary";
      })
      && !evalFails (withExtra {
        configuration.wal.compression = "gzip";
        instanceSidecarConfiguration.logLevel = "debug";
      })
    )
    || throw "backup extraSpec locks: a locked path passed, or the control failed";

  # With an in-cluster store as endpointService, the ObjectStore's
  # endpointURL is the store's Service, with the scheme from
  # backup.endpointScheme, which the instance pods get egress to, and
  # backup.extraSpec may not set another endpoint. A store outside the
  # cluster opens no in-cluster path. Without endpointService, an
  # endpointURL naming a host inside the cluster is refused where egress is
  # enforced and accepted where it is not, and endpointScheme is refused.
  cnpg-cluster-backup-endpoint-service =
    let
      # An S3 store whose root is its Service, listening on TCP 7070.
      storePackage =
        { scope, kix, ... }:
        {
          meta = {
            description = "S3 store stand-in";
            owner = "platform";
          };
          build =
            { self, ... }:
            {
              deployment = scope.mkDeployment {
                name = "s3";
                availability.max = "none";
                spec = {
                  replicas = 1;
                  selector.matchLabels = scope.selectorLabels;
                  template.spec.containers = [
                    {
                      name = "s3";
                      image = "example.com/s3:1";
                      ports = [ (kix.port "s3" 7070) ];
                    }
                  ];
                };
              };
              service = self.deployment |> kix.service.fromWorkload { name = "s3"; } |> scope.mkResource;
              root = self.service;
            };
        };
      withStore =
        backup:
        backups {
          inherit backup;
          modules = [
            netpolOn
            (
              { ref, ... }:
              {
                instances.data = {
                  s3.package = storePackage;
                  postgres.deps.endpointService = ref.data.s3;
                };
              }
            )
          ];
        };
      all = ms (withStore {
        destinationPath = "s3://backups/pg";
      });
      store = byName "postgres-backup" (ofKind "ObjectStore" all);
      storeUrl = store.spec.configuration.endpointURL;
      httpsUrl =
        (byName "postgres-backup" (
          ofKind "ObjectStore" (
            ms (withStore {
              destinationPath = "s3://backups/pg";
              endpointScheme = "https";
            })
          )
        )).spec.configuration.endpointURL;
      # The store's address as a literal endpointURL, without endpointService,
      # on a cluster that enforces egress unless `enforced` is false.
      literalOn =
        enforced: url:
        backups {
          backup = {
            destinationPath = "s3://backups/pg";
            extraSpec.configuration.endpointURL = url;
          };
          modules = lib.optional enforced netpolOn;
        };
      literal = literalOn true;
      policies = ofKind "CiliumNetworkPolicy" all;
      toStore = builtins.filter (
        p:
        (p.spec.endpointSelector.matchLabels or { }) == {
          "cnpg.io/cluster" = "postgres";
        }
        && lib.hasInfix "7070" (builtins.toJSON p.spec)
      ) policies;
    in
    (
      lib.hasPrefix "http://s3.data.svc." storeUrl
      && httpsUrl == "https://${lib.removePrefix "http://" storeUrl}"
      && toStore != [ ]
      && byName "postgres-backup-egress" policies == null
      && evalFails (withStore {
        destinationPath = "s3://backups/pg";
        extraSpec.configuration.endpointURL = "https://s3.example.com";
      })
      && evalFails (literal storeUrl)
      && evalFails (literal "http://s3.data.svc:7070")
      && evalFails (literal "http://S3.data.svc.:7070/bucket")
      && evalFails (literal "http://minio:9000")
      && !evalFails (literal "http://s3.data.example.com:7070")
      # Without egress enforcement the pods reach the store anyway (K0607).
      && !evalFails (literalOn false "http://s3.data.svc:7070")
      && !evalFails (literalOn false "http://minio:9000")
      && evalFails (backups {
        backup = {
          destinationPath = "s3://backups/pg";
          endpointScheme = "https";
        };
      })
    )
    || throw "endpointService: ${
      builtins.toJSON {
        endpoint = store.spec.configuration.endpointURL or null;
        policies = map (p: p.metadata.name) policies;
      }
    }";

  # The schedule, destination, and retention checks: a five-field crontab,
  # a descriptor robfig/cron does not know, a destination that is not an
  # s3:// URL, a malformed retention, and an endpoint that is not a URL are
  # refused; six fields and the known descriptors pass.
  cnpg-cluster-backup-refusals =
    let
      scheduleMessages =
        schedule:
        failedMessages {
          package = clusterPackage;
          instanceName = "postgres";
          config.backup = {
            destinationPath = "s3://backups/pg";
            inherit schedule;
          };
        };
      fiveFields = scheduleMessages "0 2 * * *";
      sixFields = scheduleMessages "0 0 2 * * *";
      descriptor = scheduleMessages "@every 12h";
      everyMixed = scheduleMessages "@every 1h30m";
      daily = scheduleMessages "@midnight";
      reboot = scheduleMessages "@reboot";
      everyBad = scheduleMessages "@every day";
      withBackup =
        backup:
        backups {
          backup = {
            destinationPath = "s3://backups/pg";
          }
          // backup;
        };
    in
    (
      says ''backup.schedule "0 2 * * *" has 5 fields'' fiveFields
      && sixFields == [ ]
      && descriptor == [ ]
      && everyMixed == [ ]
      && daily == [ ]
      && says ''backup.schedule "@reboot" is not a descriptor'' reboot
      && says ''backup.schedule "@every day" is not a descriptor'' everyBad
      && evalFails (withBackup {
        destinationPath = "gs://backups/pg";
      })
      && evalFails (withBackup {
        retention = "30 days";
      })
      && evalFails (withBackup {
        extraSpec.configuration.endpointURL = "s3.example.com";
      })
      && !evalFails (withBackup {
        retention = "4w";
      })
    )
    || throw "backup refusals: ${
      builtins.toJSON {
        inherit
          fiveFields
          sixFields
          descriptor
          everyMixed
          daily
          reboot
          everyBad
          ;
      }
    }";

  # The plugin's serverName defaults to <namespace>-<instance>, so
  # same-named instances in two namespaces archive to different folders;
  # backup.serverName replaces it, and a name with a slash is refused.
  cnpg-cluster-backup-server-name =
    let
      serverNameOf =
        backup:
        (builtins.head
          (clusterSpec (backups {
            backup = {
              destinationPath = "s3://backups/pg";
            }
            // backup;
          })).plugins
        ).parameters.serverName;
      default = serverNameOf { };
      set = serverNameOf { serverName = "postgres"; };
    in
    (
      default == "data-postgres"
      && set == "postgres"
      && evalFails (backups {
        backup = {
          destinationPath = "s3://backups/pg";
          serverName = "a/b";
        };
      })
    )
    || throw "backup serverName: ${builtins.toJSON { inherit default set; }}";

  # Under Cilium, the world egress rule for a store outside the cluster
  # opens the endpointURL's port, or 443 without an endpointURL, to the
  # instance pods.
  cnpg-cluster-backup-world-egress-port =
    let
      egressOf =
        backup:
        let
          all = ms (backups {
            backup = {
              destinationPath = "s3://backups/pg";
            }
            // backup;
            modules = [
              {
                cluster.roles.cni = {
                  binding = "shadowable";
                  provider = "cilium (environment)";
                };
                networkPolicy.enable = true;
                instances.net.cilium.package = ciliumPackage;
                instances.net.platform-cilium.package = eval.mkImport {
                  roles = [ "cni" ];
                  out.helmChartConfig = null;
                };
              }
            ];
          });
        in
        (byName "postgres-backup-egress" (ofKind "CiliumNetworkPolicy" all)).spec.egress;
      explicit = egressOf { extraSpec.configuration.endpointURL = "https://s3.example.com:9000/x"; };
      byScheme = egressOf { extraSpec.configuration.endpointURL = "http://s3.example.com"; };
      aws = egressOf { };
      rule = port: [
        {
          toEntities = [ "world" ];
          toPorts = [
            {
              ports = [
                {
                  inherit port;
                  protocol = "TCP";
                }
              ];
            }
          ];
        }
      ];
    in
    (explicit == rule "9000" && byScheme == rule "80" && aws == rule "443")
    || throw "backup world egress: ${builtins.toJSON { inherit explicit byScheme aws; }}";

  # mkObjectStore refuses a Secret selector named by a literal string and
  # accepts one marked with kix.untrackedRef.
  cnpg-barman-cloud-object-store-literal-secret =
    let
      withCA =
        name:
        backups {
          backup = {
            destinationPath = "s3://backups/pg";
            extraSpec.configuration.endpointCA = {
              inherit name;
              key = "ca.crt";
            };
          };
        };
    in
    (
      evalFails (withCA "store-ca")
      && !evalFails (
        withCA (
          kixlib.untrackedRef {
            name = "store-ca";
            kind = "Secret";
          }
        )
      )
    )
    || throw "mkObjectStore: the literal Secret name passed, or the untracked one failed";

  # The plugin must run in the operator's namespace.
  cnpg-barman-cloud-operator-namespace =
    (
      evalFails (backups {
        pluginNamespace = "backup-system";
      })
      && !evalFails (backups { })
    )
    || throw "cnpg-barman-cloud namespace: another namespace passed, or the control failed";

  # The plugin's Service carries the label and annotations the operator
  # discovers it by, and the server certificate names that Service.
  cnpg-barman-cloud-registration =
    let
      all = ms (backups { });
      service = byName "cnpg-barman-cloud" (ofKind "Service" all);
      certificate = byName "cnpg-barman-cloud-server" (ofKind "Certificate" all);
      deployment = byName "cnpg-barman-cloud" (ofKind "Deployment" all);
      secretNames = map (v: v.secret.secretName) deployment.spec.template.spec.volumes;
    in
    (
      service.metadata.labels."cnpg.io/pluginName" == "barman-cloud.cloudnative-pg.io"
      && service.metadata.annotations."cnpg.io/pluginPort" == "9090"
      && service.metadata.annotations."cnpg.io/pluginServerSecret" == certificate.spec.secretName
      && builtins.elem service.metadata.annotations."cnpg.io/pluginClientSecret" secretNames
      && certificate.spec.dnsNames == [ service.metadata.name ]
      && deployment.spec.strategy.type == "Recreate"
    )
    || throw "plugin registration: ${
      builtins.toJSON {
        service = service.metadata;
        certificate = certificate.spec;
      }
    }";

  # The plugin's refusals: an image or sidecar tag of another minor, a flag
  # the package sets, and SIDECAR_IMAGE in env; the defaults, another flag,
  # and another variable pass.
  cnpg-barman-cloud-refusals =
    let
      messages =
        config:
        failedMessages {
          package = barmanPackage;
          instanceName = "cnpg-barman-cloud";
          namespaceName = "cnpg-system";
          inherit config;
        };
      oldImage = messages { image.tag = "v0.15.1"; };
      oldSidecar = messages { sidecar.image.tag = "v0.15.1"; };
      fine = messages { image.tag = "v0.16.0"; };
    in
    (
      says ''image.tag "v0.15.1" is not a v0.16 release'' oldImage
      && says ''sidecar.image.tag "v0.15.1" is not a v0.16 release'' oldSidecar
      && fine == [ ]
      && evalFails (backups {
        pluginConfig.extraArgs = [ "--server-address=:9091" ];
      })
      && evalFails (backups {
        pluginConfig.env.SIDECAR_IMAGE = "example.com/sidecar:1";
      })
      && !evalFails (backups {
        pluginConfig = {
          extraArgs = [ "--log-level=debug" ];
          env.GOMEMLIMIT = "200MiB";
        };
      })
    )
    || throw "cnpg-barman-cloud refusals: ${builtins.toJSON { inherit oldImage oldSidecar fine; }}";

  # The vendored definition and roles come from the package's release.
  cnpg-barman-cloud-sources-match-release =
    let
      release =
        (barmanPackage {
          scope = {
            instanceName = "cnpg-barman-cloud";
            namespaceName = "cnpg-system";
          };
          inherit lib;
          kix = kixlib;
          availability = "none";
        }).meta.version;
      dir = ../../../packages/experimental/cnpg-barman-cloud;
      stray = builtins.filter (u: !(lib.hasInfix "/${release}/" u)) (
        sourceUrls (dir + "/crds/sources.txt") ++ sourceUrls (dir + "/rbac/sources.txt")
      );
    in
    stray == [ ] || throw "sources.txt URLs not at ${release}: ${builtins.toJSON stray}";

  # The plugin runs one pod at `none` and two above it, since every pod
  # serves the operator's calls.
  cnpg-barman-cloud-replicas-follow-level =
    let
      replicasAt =
        level:
        (byName "cnpg-barman-cloud" (
          ofKind "Deployment" (
            ms (backups {
              modules = [
                {
                  cluster.capabilities.multiNode = true;
                  instances.cnpg-system.cnpg-barman-cloud.availability = level;
                }
              ];
            })
          )
        )).spec.replicas;
    in
    (replicasAt "none" == 1 && replicasAt "pod" == 2 && replicasAt "node" == 2)
    || throw "cnpg-barman-cloud replicas: none ${toString (replicasAt "none")}, node ${toString (replicasAt "node")}";

  # A cnpg-database on a pooler creates its role and database on the
  # pooler's Cluster and hands consumers the pooler's Service. The Pooler
  # waits for the operator's webhook check, and the pooler pods get egress
  # to the instance pods, which admit them, on TCP 5432.
  cnpg-pooler-database =
    let
      cluster = pooled { modules = [ netpolOn ]; };
      all = ms cluster;
      pooler = byName "pooler" (ofKind "Pooler" all);
      role = byName "data-app-db" (ofKind "DatabaseRole" all);
      credentials = byName "app-db-credentials" (ofKind "Secret" all);
      policies = ofKind "CiliumNetworkPolicy" all;
      checkHash = hashOf cluster.instances.cnpg-system.cnpg-operator.raw.webhookCheck;
      egress = byName "pooler-pooler-egress" policies;
      ingress = byName "pooler-pooler-to-instances" policies;
    in
    (
      pooler.spec.cluster.name == "postgres"
      && pooler.spec.type == "rw"
      && pooler.spec.pgbouncer.poolMode == "session"
      && role.spec.cluster.name == "postgres"
      && lib.hasPrefix "pooler.data.svc." credentials.stringData.host
      && lib.hasInfix checkHash (dependsOn pooler)
      && egress != null
      && lib.hasInfix ''"cnpg.io/podRole":"instance"'' (builtins.toJSON egress.spec)
      && ingress != null
      && lib.hasInfix ''"cnpg.io/poolerName":"pooler"'' (builtins.toJSON ingress.spec)
    )
    || throw "pooler: ${
      builtins.toJSON {
        pooler = pooler.spec or null;
        host = credentials.stringData.host or null;
        policies = map (p: p.metadata.name) policies;
      }
    }";

  # At `node` two pooler pods spread hard over nodes and roll out without a
  # surge pod, so a new pod counts the old revision's pods. One pod gets
  # neither.
  cnpg-pooler-placement =
    let
      poolerOf = cluster: (byName "pooler" (ofKind "Pooler" (ms cluster))).spec;
      two = poolerOf (pooled { });
      one = poolerOf (pooled {
        poolerConfig.instances = 1;
      });
      spread = two.template.spec.topologySpreadConstraints;
    in
    (
      two.instances == 2
      && builtins.any (
        c: c.topologyKey == "kubernetes.io/hostname" && c.whenUnsatisfiable == "DoNotSchedule"
      ) spread
      && builtins.all (c: !(c ? matchLabelKeys)) spread
      &&
        two.deploymentStrategy.rollingUpdate == {
          maxSurge = 0;
          maxUnavailable = 1;
        }
      && !(one ? deploymentStrategy)
      && !(one.template.spec ? topologySpreadConstraints)
      # A rollout in extraSpec that starts surge pods is refused at `node`
      # ([K1335]); one that does not is kept.
      && evalFails (pooled {
        poolerConfig.extraSpec.deploymentStrategy = {
          type = "RollingUpdate";
          rollingUpdate.maxSurge = 1;
        };
      })
      &&
        (poolerOf (pooled {
          poolerConfig.extraSpec.deploymentStrategy.type = "Recreate";
        })).deploymentStrategy.type == "Recreate"
    )
    || throw "pooler placement: ${builtins.toJSON { inherit one two; }}";

  # The pooler's refusals: an instance name that is not a DNS-1035 label,
  # monitoring.enablePodMonitor, a locked extraSpec path, a pooler in
  # another namespace than its cluster, and a pooler on a stackgres-cluster;
  # the defaults and a pgbouncer parameter pass.
  cnpg-pooler-refusals =
    let
      messages =
        instanceName: config:
        failedMessages {
          package = poolerPackage;
          inherit instanceName config;
        };
      badName = messages "Pooler" { };
      podMonitor = messages "pooler" { extraSpec.monitoring.enablePodMonitor = true; };
      fine = messages "pooler" { extraSpec.pgbouncer.poolMode = "transaction"; };
    in
    (
      says "is not a DNS-1035 label" badName
      && says "extraSpec sets monitoring.enablePodMonitor" podMonitor
      && fine == [ ]
      && evalFails (pooled {
        poolerConfig.extraSpec.instances = 3;
      })
      && evalFails (pooled {
        poolerConfig.extraSpec.template.spec.containers = [ ];
      })
      && evalFails (pooled {
        poolerNamespace = "apps";
      })
      && evalFails (pooled {
        postgres = stackgresClusterPackage;
      })
      && !evalFails (pooled {
        poolerConfig.extraSpec.pgbouncer.parameters.max_client_conn = "500";
      })
    )
    || throw "cnpg-pooler refusals: ${builtins.toJSON { inherit badName podMonitor fine; }}";

  # The rules select on the PodMonitor's job and render only with a
  # prometheus dependency and metrics on. The replication rules need more
  # than one instance and the backup rules need `backup`.
  cnpg-cluster-alerts =
    let
      withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
      rulesOf = cluster: alertRulesOf "PrometheusRule" "postgres" (ms cluster);
      plain =
        clusterConfig:
        rulesOf (cnpg {
          inherit clusterConfig;
          database = null;
          extra = withPrometheus;
        });
      one = plain { instances = 1; };
      two = plain { instances = 2; };
      ownWalVolume = plain {
        instances = 2;
        extraSpec.walStorage.size = "10Gi";
      };
      backedUp = rulesOf (backups {
        modules = [ withPrometheus ];
      });
      replication = [
        "CNPGClusterMultiplePrimaries"
        "CNPGStandbysNotStreaming"
        "CNPGReplicationLagHigh"
      ];
      backupRules = [
        "CNPGWALArchivingFailing"
        "CNPGWALArchivingStalled"
        "CNPGWALArchiveBehind"
        "CNPGBackupMissing"
        "CNPGBackupNeverCompleted"
        "CNPGBackupFailed"
        "CNPGBackupMetricsMissing"
      ];
      hasAll = names: rules: lib.all (n: rules ? ${n}) names;
      hasNone = names: rules: !lib.any (n: rules ? ${n}) names;
    in
    (
      allSelect ''namespace="data",job="data/postgres"'' two
      && allSelect ''namespace="data",job="data/postgres"'' backedUp
      && one ? CNPGClusterDown
      && hasNone replication one
      && hasAll replication two
      && hasNone backupRules two
      && hasAll backupRules backedUp
      # The databases take room from WAL only where they share its volume.
      && lib.hasInfix "cnpg_pg_database_size_bytes" two.CNPGReplicationSlotFillingVolume.expr
      && lib.hasSuffix " > 5368709120" ownWalVolume.CNPGReplicationSlotFillingVolume.expr
      &&
        rulesOf (cnpg {
          database = null;
        }) == null
      && plain { metrics.enabled = false; } == null
    )
    || throw "cnpg-cluster alerts: one ${builtins.toJSON (builtins.attrNames one)}, two ${builtins.toJSON (builtins.attrNames two)}, backup ${builtins.toJSON (builtins.attrNames backedUp)}";

  # The kept WAL is a tenth of the volume that holds it, between 512 MB, which
  # is the operator's default and not rendered, and 4 GB. Only with a standby
  # and a backup. A value set by hand wins, and the alert follows each.
  cnpg-cluster-wal-keep =
    let
      withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
      cluster =
        config:
        backups {
          modules = [
            withPrometheus
            { instances.data.postgres = { inherit config; }; }
          ];
        };
      # What the Cluster says, and the bytes at which the alert fires.
      look =
        config:
        let
          m = ms (cluster config);
          rules = alertRulesOf "PrometheusRule" "postgres" m;
        in
        [
          ((byName "postgres" (ofKind "Cluster" m)).spec.postgresql.parameters.wal_keep_size or null)
          (
            lib.toInt (
              builtins.head (builtins.match ".*[*] 16777216 > ([0-9]+) and .*" rules.CNPGWALArchiveBehind.expr)
            )
            / 1048576
          )
        ];
      sized = size: {
        instances = 2;
        storage = { inherit size; };
      };
      got = {
        small = look (sized "5Gi");
        middle = look (sized "20Gi");
        large = look (sized "50Gi");
        walVolume = look (sized "50Gi" // { extraSpec.walStorage.size = "10Gi"; });
        alone = look (sized "50Gi" // { instances = 1; });
        option = look (sized "50Gi" // { walKeepSize = "1Gi"; });
        byHand = look (sized "50Gi" // { extraSpec.postgresql.parameters.wal_keep_size = "3GB"; });
        byHandNumber = look (sized "50Gi" // { extraSpec.postgresql.parameters.wal_keep_size = "800"; });
      };
      want = {
        small = [
          null
          256
        ];
        middle = [
          "2048MB"
          1024
        ];
        large = [
          "4096MB"
          2048
        ];
        walVolume = [
          "1024MB"
          512
        ];
        alone = [
          null
          256
        ];
        option = [
          "1024MB"
          512
        ];
        byHand = [
          "3GB"
          1536
        ];
        byHandNumber = [
          "800"
          400
        ];
      };
      withoutBackup = plain: (byName "postgres" (ofKind "Cluster" (ms plain))).spec ? postgresql;
    in
    (
      got == want
      && !withoutBackup (cnpg {
        clusterConfig = sized "50Gi";
        database = null;
      })
      && evalFails (
        cluster (
          sized "50Gi"
          // {
            walKeepSize = "1Gi";
            extraSpec.postgresql.parameters.wal_keep_size = "1GB";
          }
        )
      )
      && evalFails (cluster (sized "50Gi" // { extraSpec.postgresql.parameters.wal_keep_size = "much"; }))
    )
    || throw "cnpg-cluster walKeepSize: ${builtins.toJSON got}";

  # The operator's rules select its metrics Service and need a prometheus
  # dependency and metrics.enabled.
  cnpg-operator-alerts =
    let
      withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
      rulesOf =
        {
          operatorConfig ? { },
          extra ? withPrometheus,
        }:
        alertRulesOf "PrometheusRule" "cnpg-operator" (
          ms (cnpg {
            inherit operatorConfig extra;
            database = null;
          })
        );
      rules = rulesOf { };
    in
    (
      allSelect ''namespace="cnpg-system",service="cnpg-operator-metrics"'' rules
      &&
        builtins.attrNames rules == [
          "CNPGOperatorDown"
          "CNPGOperatorReconcileErrors"
        ]
      && rulesOf { extra = { }; } == null
      && rulesOf { operatorConfig.metrics.enabled = false; } == null
    )
    || throw "cnpg-operator alerts: ${builtins.toJSON (builtins.attrNames rules)}";

  # An import names the source in externalClusters, by the service-ref's
  # DNS name and port and the password Secret's key, and copies the one
  # database into the application database extraSpec names. The service-ref
  # renders its import marker with the selector and ports.
  cnpg-cluster-import-renders =
    let
      cluster = imported { };
      all = ms cluster;
      spec = clusterSpec cluster;
      source = builtins.head spec.externalClusters;
      marker = byName "service-ref-old-db-old-db" (ofKind "PackageInstance" all);
    in
    (
      spec.bootstrap.initdb == {
        database = "registry";
        owner = "harbor";
        import = {
          type = "microservice";
          databases = [ "registry" ];
          source.externalCluster = "import-source";
        };
      }
      && builtins.length spec.externalClusters == 1
      && source.name == "import-source"
      &&
        source.connectionParameters == {
          host = "old-db.legacy.svc.cluster.local";
          port = "5433";
          user = "postgres";
          dbname = "postgres";
          sslmode = "require";
        }
      &&
        source.password == {
          name = "old-db-password";
          key = "password";
        }
      && !(source ? sslRootCert)
      && marker != null
      && marker.metadata.namespace == "legacy"
      && marker.metadata.annotations.${kixKeys.importKind} == "Service"
      && marker.metadata.annotations.${kixKeys.importName} == "old-db"
      &&
        marker.metadata.annotations.${kixKeys.servicePorts}
        == ''[{"port":5433,"protocol":"TCP","targetPort":5432}]''
    )
    || throw "import: ${
      builtins.toJSON {
        bootstrap = spec.bootstrap or null;
        externalClusters = spec.externalClusters or null;
        marker = marker.metadata or null;
      }
    }";

  # Under default deny, the Cluster's pods, which run the import in an init
  # container, get egress to the source's pods on the port they listen on, and the source's
  # pods admit them. Without import, no policy names the source.
  cnpg-cluster-import-network-policy =
    let
      policies = c: ofKind "CiliumNetworkPolicy" (ms c);
      withImport = policies (imported {
        modules = [ netpolOn ];
      });
      egress = byName "postgres-cluster-postgres-egress" withImport;
      ingress = byName "data-postgres-cluster-postgres-to-old-db-ingress" withImport;
      toSource = builtins.filter (r: (r.stubRule or "") == "service-egress") egress.spec.egress;
      plain = policies (cnpg {
        database = null;
        extra = netpolOn;
      });
    in
    (
      egress != null
      && egress.metadata.namespace == "data"
      && egress.spec.endpointSelector.matchLabels == { "cnpg.io/cluster" = "postgres"; }
      &&
        toSource == [
          {
            stubRule = "service-egress";
            namespace = "legacy";
            selector."app.example.com/cluster" = "old-db";
            ports = [
              {
                port = 5433;
                targetPort = 5432;
                protocol = "TCP";
              }
            ];
          }
        ]
      && ingress != null
      && ingress.metadata.namespace == "legacy"
      && ingress.spec.endpointSelector.matchLabels == { "app.example.com/cluster" = "old-db"; }
      && lib.hasInfix ''"cnpg.io/cluster":"postgres"'' (builtins.toJSON ingress.spec.ingress)
      && !(lib.hasInfix "old-db" (builtins.toJSON plain))
    )
    || throw "import policies: ${builtins.toJSON (map (p: p.metadata.name) withImport)} egress: ${
      builtins.toJSON (egress.spec or null)
    } ingress: ${builtins.toJSON (ingress.spec or null)}";

  # A managed cnpg-cluster can be the source, through its out.fqdn and
  # out.port. A monolith import copies roles too, and takes `*`. import's
  # extraSpec merges into bootstrap.initdb.import.
  cnpg-cluster-import-from-cnpg-cluster =
    let
      cluster = imported {
        importConfig = {
          type = "monolith";
          databases = [ "*" ];
          roles = [ "*" ];
          user = "postgres";
          sslMode = "require";
          extraSpec.pgDumpExtraOptions = [ "--jobs=2" ];
        };
        extraSpec = { };
        deps = ref: {
          importSource = ref.data.old-pg;
          importPassword = ref.data.old-db-password;
        };
        extra.old-pg = {
          package = clusterPackage;
          config.instances = 1;
        };
      };
      spec = clusterSpec cluster;
      source = builtins.head spec.externalClusters;
    in
    (
      spec.bootstrap.initdb.import == {
        type = "monolith";
        databases = [ "*" ];
        roles = [ "*" ];
        source.externalCluster = "import-source";
        pgDumpExtraOptions = [ "--jobs=2" ];
      }
      && source.connectionParameters.host == "old-pg-rw.data.svc.cluster.local"
      && source.connectionParameters.port == "5432"
    )
    || throw "monolith import: ${builtins.toJSON (spec.bootstrap or null)} ${
      builtins.toJSON (spec.externalClusters or null)
    }";

  # verify-full checks the source's certificate against importCa's ca.crt.
  cnpg-cluster-import-verifies-with-ca =
    let
      cluster = imported {
        importConfig = {
          databases = [ "registry" ];
          user = "postgres";
        };
        deps = ref: {
          importSource = ref.legacy.old-db;
          importPassword = ref.data.old-db-password;
          importCa = ref.data.old-db-ca;
        };
        extra.old-db-ca = {
          package = secretPackage;
          config.stringData."ca.crt" = "not a real certificate";
        };
      };
      source = builtins.head (clusterSpec cluster).externalClusters;
    in
    (
      source.connectionParameters.sslmode == "verify-full"
      &&
        source.sslRootCert == {
          name = "old-db-ca";
          key = "ca.crt";
        }
    )
    || throw "verify-full: ${builtins.toJSON source}";

  # The import's refusals, each beside a configuration that builds: no
  # source, no password, a source without an address, a password Secret
  # without the key, verify-full without a CA, a CA nothing checks, and
  # extraSpec or import.extraSpec setting what the package owns.
  cnpg-cluster-import-refusals =
    let
      wired = ref: {
        importSource = ref.legacy.old-db;
        importPassword = ref.data.old-db-password;
      };
      require = {
        databases = [ "registry" ];
        user = "postgres";
        sslMode = "require";
      };
      plainSource = eval.mkImport {
        out = {
          fqdn = "plain-db.data.svc.cluster.local";
          port = "5432";
          tls = false;
        };
      };
    in
    (
      !(evalFails (imported { }))
      && evalFails (imported {
        deps = ref: { importPassword = ref.data.old-db-password; };
      })
      && evalFails (imported {
        deps = ref: { importSource = ref.legacy.old-db; };
      })
      && evalFails (imported {
        deps = ref: wired ref // { importSource = ref.data.old-db-password; };
      })
      && evalFails (imported {
        importConfig = require // {
          passwordKey = "secret";
        };
      })
      && evalFails (imported {
        importConfig = removeAttrs require [ "sslMode" ];
      })
      && evalFails (imported {
        deps = ref: wired ref // { importCa = ref.data.old-db-password; };
      })
      && evalFails (imported {
        extraSpec.externalClusters = [ { name = "other"; } ];
      })
      && evalFails (imported {
        extraSpec.bootstrap.initdb.import.type = "monolith";
      })
      && evalFails (imported {
        importConfig = require // {
          extraSpec.source.externalCluster = "other";
        };
      })
      && evalFails (imported {
        importConfig = require // {
          extraSpec.databases = [ "other" ];
        };
      })
      && !(evalFails (imported {
        importConfig = require // {
          extraSpec.schemaOnly = true;
        };
      }))
      # A source that serves no TLS, with a mode that needs it, and with one that does not.
      && evalFails (imported {
        deps = ref: wired ref // { importSource = ref.data.plain-db; };
        extra.plain-db.package = plainSource;
      })
      && !(evalFails (imported {
        importConfig = require // {
          sslMode = "disable";
        };
        deps = ref: wired ref // { importSource = ref.data.plain-db; };
        extra.plain-db.package = plainSource;
      }))
      # Import dependencies wired while import is null.
      && evalFails (imported {
        importConfig = null;
      })
      && evalFails (imported {
        importConfig = null;
        extraSpec = { };
        deps = ref: { importPassword = ref.data.old-db-password; };
      })
      && !(evalFails (imported {
        importConfig = null;
        extraSpec = { };
        deps = _: { };
      }))
      # bootstrap.initdb.import through extraSpec, with import null.
      && evalFails (cnpg {
        database = null;
        clusterConfig.extraSpec.bootstrap.initdb.import = {
          type = "microservice";
          databases = [ "app" ];
          source.externalCluster = "other";
        };
      })
      && !(evalFails (cnpg {
        database = null;
        clusterConfig.extraSpec.externalClusters = [ { name = "other"; } ];
      }))
    )
    || throw "an import refusal did not hold, or its control failed";

  # The import's assertions: a microservice import takes exactly one named
  # database and no roles, and a Cluster bootstraps one way. Each has a
  # control that passes.
  cnpg-cluster-import-assertions =
    let
      messages =
        config:
        failedMessages {
          package = clusterPackage;
          instanceName = "postgres";
          inherit config;
        };
      base = {
        databases = [ "registry" ];
        user = "postgres";
      };
    in
    (
      messages { import = base; } == [ ]
      && says "exactly one named database" (messages {
        import = base // {
          databases = [
            "a"
            "b"
          ];
        };
      })
      && says "exactly one named database" (messages {
        import = base // {
          databases = [ "*" ];
        };
      })
      && says "exactly one named database" (messages {
        import = base // {
          databases = [ "app*" ];
        };
      })
      && says "beside names" (messages {
        import = base // {
          type = "monolith";
          databases = [
            "*"
            "a"
          ];
        };
      })
      && says "beside names" (messages {
        import = base // {
          type = "monolith";
          roles = [
            "*"
            "r"
          ];
        };
      })
      && says "microservice import only" (messages {
        import = base // {
          type = "monolith";
          extraSpec.postImportApplicationSQL = [ "ANALYZE" ];
        };
      })
      &&
        messages {
          import = base // {
            extraSpec.postImportApplicationSQL = [ "ANALYZE" ];
          };
        } == [ ]
      &&
        messages {
          import = base // {
            type = "monolith";
            databases = [
              "a"
              "b"
            ];
            roles = [ "*" ];
          };
        } == [ ]
      && says "copies no roles" (messages {
        import = base // {
          roles = [ "app" ];
        };
      })
      && says "bootstraps one way" (messages {
        import = base;
        extraSpec.bootstrap.recovery.source = "backup";
      })
      && says "bootstraps one way" (messages {
        import = base;
        extraSpec.bootstrap.pg_basebackup.source = "other";
      })
      && messages { extraSpec.bootstrap.recovery.source = "backup"; } == [ ]
    )
    || throw "import assertions: ${
      builtins.toJSON (messages {
        import = base // {
          roles = [ "app" ];
        };
      })
    }";
}
