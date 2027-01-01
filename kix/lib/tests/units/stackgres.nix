# Tests for the stackgres packages and the kix/lib behaviour they rely on:
# kix.availability.spreadConstraints (the spread rule for operator-placed
# operands), the refusals of stackgres-operator, stackgres-cluster, and
# stackgres-object-storage, the operand image table, the rendered
# SGCluster, the webhook check that StackGres custom resources wait for,
# the alert rules of stackgres-operator and stackgres-cluster and what
# each is gated on,
# stackgres-database's names in the cluster's namespace, its refusal of
# the removed password options, and its two routes for the `password`
# dependency.

{
  lib,
  kixlib,
  kixKeys,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  singleNode,
  multiZone,
  alertRulesOf,
  allSelect,
  prometheusStub,
  netpolOn,
  failedMessages,
  ...
}:

let
  operatorPackage = import ../../../packages/experimental/stackgres-operator;
  clusterPackage = import ../../../packages/experimental/stackgres-cluster;
  objectStoragePackage = import ../../../packages/experimental/stackgres-object-storage;
  databasePackage = import ../../../packages/experimental/stackgres-database;
  secretPackage = import ../../../packages/stable/secret;
  secretRefPackage = import ../../../packages/stable/secret-ref;
  releaseTable = import ../../../packages/experimental/stackgres-operator/release.nix {
    inherit lib;
  };

  says = fragment: messages: builtins.any (m: lib.hasInfix fragment m) messages;

  # The operator, a cluster with `config`, and an object storage when
  # `objectStorage` is set, in the namespaces StackGres users pick.
  sgCluster =
    {
      config ? { },
      operatorConfig ? { },
      objectStorage ? null,
      extra ? { },
    }:
    mkCluster [
      {
        instances.stackgres-system.stackgres-operator = {
          package = operatorPackage;
          config = operatorConfig;
        };
        instances.data = {
          postgres = {
            package = clusterPackage;
            inherit config;
          };
        }
        // lib.optionalAttrs (objectStorage != null) {
          s3-credentials = {
            package = secretPackage;
            aliases = [ "storageCredentials" ];
            config.stringData = {
              accessKeyId = "id";
              secretAccessKey = "key";
            };
          };
          backups = {
            package = objectStoragePackage;
            config = objectStorage;
          };
        };
      }
      extra
    ];
  sgClusterSpec = cluster: (byName "postgres" (ofKind "SGCluster" (manifests cluster))).spec;
  storage = {
    type = "s3Compatible";
    bucket = "backups";
  };

  zoneKey = "topology.kubernetes.io/zone";
  hostKey = "kubernetes.io/hostname";
  selector.app = "operand";

  spread =
    level: failureDomainKeys:
    kixlib.availability.spreadConstraints {
      inherit level selector;
      topology = {
        inherit zoneKey hostKey failureDomainKeys;
      };
    };

  # A hard constraint limits the pods per domain with `minDomains` and
  # counts the pods on every node. A soft one leaves out tainted nodes.
  constraint =
    key: whenUnsatisfiable:
    {
      topologyKey = key;
      maxSkew = 1;
      inherit whenUnsatisfiable;
      labelSelector.matchLabels = selector;
    }
    // (
      if whenUnsatisfiable == "DoNotSchedule" then
        {
          minDomains = 2147483647;
          nodeTaintsPolicy = "Ignore";
          nodeAffinityPolicy = "Ignore";
        }
      else
        { nodeTaintsPolicy = "Honor"; }
    );
in
{
  # At zone on a multi-zone cluster: the zone key and the host key are hard.
  stackgres-spread-zone =
    let
      got = spread "zone" [
        zoneKey
        hostKey
      ];
    in
    got == [
      (constraint zoneKey "DoNotSchedule")
      (constraint hostKey "DoNotSchedule")
    ]
    || throw "spreadConstraints at zone: ${builtins.toJSON got}";

  # At node on a single-zone cluster: the host key is hard.
  stackgres-spread-node =
    let
      got = spread "node" [ hostKey ];
    in
    got == [ (constraint hostKey "DoNotSchedule") ]
    || throw "spreadConstraints at node: ${builtins.toJSON got}";

  # A single-node cluster has no failure-domain keys and gets no constraints.
  stackgres-spread-single-node =
    let
      got = spread "none" [ ];
    in
    got == [ ] || throw "spreadConstraints on a single node: ${builtins.toJSON got}";

  # The StackGres CRDs refuse quantities Kubernetes accepts: the messages
  # name the pattern and a value that fits.
  stackgres-cluster-quantity-patterns =
    let
      got = failedMessages {
        package = clusterPackage;
        instanceName = "postgres";
        config = {
          instanceProfile = {
            cpu = "1.5";
            memory = "2G";
          };
          persistentVolume.size = "20G";
        };
      };
      fine = failedMessages {
        package = clusterPackage;
        instanceName = "postgres";
        config = {
          instanceProfile = {
            cpu = "1500m";
            memory = "1.5Gi";
          };
          persistentVolume.size = "1Ti";
        };
      };
    in
    (
      says ''instanceProfile.cpu is "1.5", which StackGres refuses: it must match ^[1-9][0-9]*[m]?$. Write whole cores ("2") or millicores ("1500m").'' got
      && says ''instanceProfile.memory is "2G", which StackGres refuses'' got
      && says ''persistentVolume.size is "20G", which StackGres refuses: it must match ^[0-9]+(\.[0-9]+)?(Mi|Gi|Ti)$. Use Mi, Gi, or Ti, such as "20Gi".'' got
      && fine == [ ]
    )
    || throw "stackgres-cluster quantity refusals: ${builtins.toJSON { inherit got fine; }}";

  # The other stackgres-cluster assertions, one message each.
  stackgres-cluster-refusals =
    let
      longName = "a" + lib.concatStrings (lib.replicate 44 "b");
      named = failedMessages {
        package = clusterPackage;
        instanceName = longName;
      };
      got = failedMessages {
        package = clusterPackage;
        instanceName = "postgres";
        config = {
          extraSpec.pods.disableEnvoy = false;
          backups = [
            { sgObjectStorage = "other"; }
            { cronSchedule = "0 2 * * 0"; }
          ];
          scripts = [ { name = "empty"; } ];
          extensions = [
            {
              name = "vector";
              version = "0.7.0";
            }
            {
              name = "vector";
              version = "0.8.0";
            }
          ];
        };
      };
    in
    (
      says ''StackGres limits an SGCluster name to 44 characters matching ^[a-z]([-a-z0-9]*[a-z0-9])?$; "${longName}" is 45 characters. Rename the instance.'' named
      && says "extraSpec sets pods.disableEnvoy = false." got
      && says "backups entries take sgObjectStorage from the sgObjectStorage dependency. Remove it." got
      && says "backups has more than one entry, but StackGres schedules backups only from the first entry" got
      && !(says "backups has more than one entry" (failedMessages {
        package = clusterPackage;
        instanceName = "postgres";
        config.backups = [ { } ];
      }))
      && says "scripts entry 0 must set exactly one of script or scriptFrom." got
      && says "extensions lists conflicting versions (0.7.0 and 0.8.0) for extension vector." got
    )
    || throw "stackgres-cluster refusals: ${builtins.toJSON { inherit named got; }}";

  # Each build refusal of stackgres-cluster fails the evaluation.
  stackgres-cluster-build-refusals =
    let
      fails = args: evalFails (sgCluster args);
      atZone = {
        extra = lib.recursiveUpdate multiZone { cluster.availability.default = "zone"; };
      };
    in
    (
      fails { config.postgres.version = "latest"; }
      && fails { config.postgres.version = "19"; }
      && fails { config.postgres.version = "17.1"; }
      # 12.22, the newest 12.x, has no published images.
      && fails { config.postgres.version = "12"; }
      && fails { config.extraSpec.postgres.flavor = "babelfish"; }
      && fails { config.backups = [ { } ]; }
      && fails (atZone // { config.extraSpec.profile = "development"; })
      && fails (atZone // { config.extraSpec.nonProductionOptions.disableClusterPodAntiAffinity = true; })
      && !(fails (
        atZone
        // {
          config.extraSpec = {
            profile = "development";
            nonProductionOptions.disableClusterPodAntiAffinity = false;
          };
        }
      ))
      && !(fails { config.postgres.version = "17.11"; })
      # At `zone` an extraSpec that empties the spread is refused ([K3077]),
      # and so are more instances than declared zones ([K1040]).
      && fails (atZone // { config.extraSpec.pods.scheduling.topologySpreadConstraints = [ ]; })
      && fails (atZone // { config.instances = 4; })
      && !(fails (atZone // { config.instances = 3; }))
    )
    || throw "stackgres-cluster build refusals";

  # The rendered SGCluster: a pooler and a script reference their resources,
  # backups name the object storage, and a single-node cluster turns off the
  # namespace-wide anti-affinity.
  stackgres-cluster-renders =
    let
      cluster = sgCluster {
        config = {
          pooling = { };
          scripts = [
            {
              name = "init";
              script = "SELECT 1";
            }
          ];
          backups = [ { compression = "zstd"; } ];
          extensions = [
            {
              name = "pg_cron";
              repository = "https://extensions.example.com/repo";
            }
          ];
        };
        objectStorage = storage;
        extra = singleNode;
      };
      spec = sgClusterSpec cluster;
      ms = manifests cluster;
      pooling = byName "postgres-pooling-config" (ofKind "SGPoolingConfig" ms);
      script = byName "postgres-init" (ofKind "SGScript" ms);
    in
    (
      spec.configurations.sgPoolingConfig == "postgres-pooling-config"
      && pooling.spec == { pgBouncer."pgbouncer.ini" = { }; }
      && spec.pods.disableConnectionPooling == false
      && spec.managedSql.scripts == [ { sgScript = "postgres-init"; } ]
      &&
        script.spec.scripts == [
          {
            name = "init";
            script = "SELECT 1";
          }
        ]
      &&
        spec.configurations.backups == [
          {
            compression = "zstd";
            reconciliationTimeout = 3600;
            sgObjectStorage = "backups";
          }
        ]
      &&
        spec.postgres.extensions == [
          {
            name = "pg_cron";
            repository = "https://extensions.example.com/repo";
          }
        ]
      && spec.nonProductionOptions == { disableClusterPodAntiAffinity = true; }
    )
    || throw "stackgres-cluster render: ${builtins.toJSON spec}";

  # On a multi-node cluster the production profile's anti-affinity stays on.
  stackgres-cluster-multi-node-keeps-anti-affinity =
    let
      spec = sgClusterSpec (sgCluster {
        extra = multiZone;
      });
    in
    !(spec ? nonProductionOptions) || throw "multi-node SGCluster: ${builtins.toJSON spec}";

  # The operator merges SGCONFIG into the live SGConfig, which can come from a
  # Helm install. Only a key that is set to false switches off what Helm set.
  stackgres-operator-switches-off-the-console-and-its-grafana =
    let
      deployment = byName "stackgres-operator" (ofKind "Deployment" (manifests (sgCluster { })));
      env = lib.concatMap (c: c.env or [ ]) deployment.spec.template.spec.containers;
      spec = (builtins.fromJSON (lib.findFirst (e: e.name == "SGCONFIG") null env).value).spec;
    in
    (!spec.deploy.restapi && !spec.deploy.collector && !spec.grafana.autoEmbed)
    || throw "SGCONFIG: ${builtins.toJSON spec}";

  # StackGres reads the CA certificate of a private extension repository from
  # a fixed path in the operator pod, and the SGConfig only names the Secret.
  stackgres-operator-mounts-the-extensions-ca =
    let
      podOf =
        operatorConfig:
        (byName "stackgres-operator" (
          ofKind "Deployment" (
            manifests (sgCluster {
              inherit operatorConfig;
            })
          )
        )).spec.template.spec;
      caVolumes = builtins.filter (v: v.name == "extensions-ca-certificate");
      withCa = podOf {
        sgConfig.extensions.caCertificate = {
          name = kixlib.untrackedRef "extensions-ca";
          key = "root.pem";
        };
      };
      mounts = pod: caVolumes (builtins.head pod.containers).volumeMounts;
    in
    (
      caVolumes withCa.volumes == [
        {
          name = "extensions-ca-certificate";
          secret = {
            secretName = "extensions-ca";
            items = [
              {
                key = "root.pem";
                path = "ca.crt";
              }
            ];
          };
        }
      ]
      && map (m: m.mountPath) (mounts withCa) == [ "/etc/stackgres-extensions-ca" ]
      && caVolumes (podOf { }).volumes == [ ]
      && mounts (podOf { }) == [ ]
      && says "sgConfig.extensions.caCertificate needs both `name` and `key`" (failedMessages {
        package = operatorPackage;
        instanceName = "stackgres-operator";
        namespaceName = "stackgres-system";
        config.sgConfig.extensions.caCertificate.name = "extensions-ca";
      })
    )
    || throw "extensions CA: ${builtins.toJSON withCa.volumes}";

  # The operator's refusals: a tag other than the release, a repository
  # outside the quay.io layout, SGConfig keys StackGres reads elsewhere, and
  # a variable the package sets.
  stackgres-operator-refusals =
    let
      got = failedMessages {
        package = operatorPackage;
        instanceName = "stackgres-operator";
        namespaceName = "stackgres-system";
        config = {
          image = {
            repository = "registry.example.com/operator";
            tag = "1.19.0";
          };
          sgConfig = {
            deploy.restapi = true;
            adminui = { };
          };
        };
      };
      jvm = failedMessages {
        package = operatorPackage;
        instanceName = "stackgres-operator";
        namespaceName = "stackgres-system";
        config.image.tag = "${releaseTable.release}-jvm";
      };
    in
    (
      says ''image.tag "1.19.0" is not StackGres ${releaseTable.release}'' got
      && says ''image.repository "registry.example.com/operator" does not end in /stackgres/operator.'' got
      && says "sgConfig sets deploy, adminui. StackGres reads these from operator variables" got
      && jvm == [ ]
      && evalFails (sgCluster {
        operatorConfig.env.SGCONFIG = "x";
      })
      && evalFails (sgCluster {
        operatorConfig.env.ALLOWED_NAMESPACES = "data";
      })
    )
    || throw "stackgres-operator refusals: ${builtins.toJSON { inherit got jvm; }}";

  # Every StackGres custom resource built through out.crds requires the
  # webhook-check Job. The Job's image takes the operator's registry prefix
  # and pull policy, and its tag is the newest kubectl entry in
  # versions.properties.
  stackgres-operator-crd-handles-gated =
    let
      cluster = sgCluster {
        config = {
          pooling = { };
          scripts = [
            {
              name = "init";
              script = "SELECT 1";
            }
          ];
        };
        operatorConfig.image = {
          repository = "registry.example.com/mirror/stackgres/operator";
          pullPolicy = "Always";
        };
        extra = singleNode;
      };
      ms = manifests cluster;
      operator = cluster.instances.stackgres-system.stackgres-operator;
      jobHash = builtins.unsafeDiscardStringContext operator.raw.webhookCheck.out.identityHash;
      dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";
      customResources = builtins.filter (
        m: lib.hasPrefix "stackgres.io/" m.apiVersion && m.kind != "SGConfig"
      ) ms;
      ungated = map (m: "${m.kind}/${m.metadata.name}") (
        builtins.filter (m: !(lib.hasInfix jobHash (dependsOn m))) customResources
      );
      kinds = lib.unique (lib.naturalSort (map (m: m.kind) customResources));
      container = builtins.head (byName "stackgres-operator-webhook-check" (ofKind "Job" ms))
        .spec.template.spec.containers;
      newestKubectl = builtins.head (
        releaseTable.kubectlImages {
          registry = "registry.example.com/mirror";
          k8sVersion = null;
        }
      );
    in
    (
      ungated == [ ]
      &&
        kinds == [
          "SGCluster"
          "SGInstanceProfile"
          "SGPoolingConfig"
          "SGPostgresConfig"
          "SGScript"
        ]
      && lib.hasPrefix "${newestKubectl}@sha256:" container.image
      && container.imagePullPolicy == "Always"
    )
    || throw "webhook-check gate: ${
      builtins.toJSON {
        inherit ungated kinds newestKubectl;
        inherit (container) image;
        imagePullPolicy = container.imagePullPolicy or null;
      }
    }";

  # The operand image table: a major takes its newest minor and the Patroni
  # build of that minor; unknown, unpublished, and `latest` versions throw.
  # Two stackgres-database instances named alike in two namespaces, on one
  # cluster, put their bootstrap Secret and Job in the cluster's namespace
  # under names that carry their own namespace, so both render. Both creating
  # one role with passwords from different files, or both owning one database, is refused.
  stackgres-database-same-name-two-namespaces =
    let
      dbIn =
        configOf: ns:
        { ref, ... }:
        {
          instances.${ns} = {
            app-db = {
              package = databasePackage;
              deps.postgres = ref.data.postgres;
              deps.password = ref.${ns}.app-db-password;
              config = configOf ns;
            };
            app-db-password = {
              package = secretPackage;
              config = {
                source = ./stackgres.nix;
                keys = [ "password" ];
              };
            };
          };
        };
      clusterWith =
        configOf:
        sgCluster {
          extra.imports = map (dbIn configOf) namespaces;
        };
      cluster = clusterWith (ns: {
        user = ns;
        database = ns;
      });
      # Both create the role `app`, with passwords from `sourceOf ns`.
      oneRole =
        sourceOf:
        sgCluster {
          extra.imports =
            map (dbIn (ns: {
              user = "app";
              database = ns;
            })) namespaces
            ++ [
              {
                instances = lib.genAttrs namespaces (ns: {
                  app-db-password.config.source = lib.mkForce (sourceOf ns);
                });
              }
            ];
        };
      namespaces = [
        "team-a"
        "team-b"
      ];
      inData =
        kind:
        map (m: m.metadata.name) (
          builtins.filter (m: m.metadata.namespace == "data") (ofKind kind (manifests cluster))
        );
      jobs = inData "Job";
      secrets = inData "Secret";
    in
    (
      builtins.elem "app-db-team-a-bootstrap" jobs
      && builtins.elem "app-db-team-b-bootstrap" jobs
      && builtins.elem "app-db-team-a-bootstrap-password" secrets
      && builtins.elem "app-db-team-b-bootstrap-password" secrets
      && evalFails (oneRole (ns: if ns == "team-a" then ./stackgres.nix else ./cnpg.nix))
      && !evalFails (oneRole (_: ./stackgres.nix))
      && evalFails (
        clusterWith (ns: {
          user = ns;
          database = "app";
        })
      )
      && !evalFails (
        clusterWith (ns: {
          user = ns;
          database = "app";
          owner = ns == "team-a";
        })
      )
    )
    || throw "stackgres-database same name: jobs ${builtins.toJSON jobs}, secrets ${builtins.toJSON secrets}";

  # The removed `password`, `passwordSource`, and `passwordHash` options
  # fail the build, and so does a database with no `password` dependency.
  # A packages.secret with a SOPS source fills both Secrets from that file
  # at deploy.
  stackgres-database-password-refused =
    let
      withDatabase =
        {
          config ? { },
          password ? {
            package = secretPackage;
            config = {
              source = ./stackgres.nix;
              keys = [ "password" ];
            };
          },
        }:
        sgCluster {
          extra =
            { ref, ... }:
            {
              instances.apps = {
                app-db = {
                  package = databasePackage;
                  deps = {
                    postgres = ref.data.postgres;
                  }
                  // lib.optionalAttrs (password != null) {
                    password = ref.apps.app-db-password;
                  };
                  inherit config;
                };
              }
              // lib.optionalAttrs (password != null) {
                app-db-password = password;
              };
            };
        };
      sops = withDatabase { };
      secretIn = name: byName name (ofKind "Secret" (manifests sops));
      fromSops =
        name:
        let
          secret = secretIn name;
        in
        secret.metadata.annotations ? ${kixKeys.sopsSource} && !(secret.stringData or { } ? password);
    in
    (
      evalFails (withDatabase {
        config.password = "pw";
      })
      && evalFails (withDatabase {
        config = {
          passwordSource = ./stackgres.nix;
          passwordHash = "hash";
        };
      })
      && evalFails (withDatabase {
        password = null;
      })
      && fromSops "app-db-credentials"
      && fromSops "app-db-apps-bootstrap-password"
    )
    || throw "stackgres-database password: ${builtins.toJSON (secretIn "app-db-credentials")}";

  # The bootstrap Job keeps one name and carries the rerun annotation. A
  # new SOPS file for the password changes the Job's rerun hash, so the
  # deploy runs it again without renaming it. A rename would be reported as
  # a stateful replacement.
  stackgres-database-bootstrap-reruns-on-new-password =
    let
      withSource =
        source:
        sgCluster {
          extra =
            { ref, ... }:
            {
              instances.apps = {
                app-db = {
                  package = databasePackage;
                  deps.postgres = ref.data.postgres;
                  deps.password = ref.apps.app-db-password;
                };
                app-db-password = {
                  package = secretPackage;
                  config = {
                    inherit source;
                    keys = [ "password" ];
                  };
                };
              };
            };
        };
      jobOf = cluster: byName "app-db-apps-bootstrap" (ofKind "Job" (manifests cluster));
      hashOf = cluster: (jobOf cluster).metadata.annotations.${kixKeys.rerunHash} or null;
      before = withSource ./stackgres.nix;
      after = withSource ./clickhouse.nix;
      job = jobOf before;
    in
    (
      job != null
      && jobOf after != null
      && job.metadata.annotations.${kixKeys.rerun} or null == kixlib.keyValues.rerunOnChange
      && hashOf before != null
      && hashOf before != hashOf after
    )
    || throw "stackgres-database bootstrap rerun: ${
      builtins.toJSON {
        name = job.metadata.name or null;
        annotations = job.metadata.annotations or null;
      }
    }";

  # A password from a secret-ref holding `username` and `password` is the
  # credentials Secret. The package renders no Secret of its own, and the
  # Job reads the password from `<instance>-<namespace>-bootstrap-password`
  # in the cluster's namespace, which the site writes. A secret-ref without
  # `username` fails.
  stackgres-database-password-secret-ref =
    let
      withRef =
        keys:
        sgCluster {
          extra =
            { ref, ... }:
            {
              instances.apps = {
                app-db = {
                  package = databasePackage;
                  deps.postgres = ref.data.postgres;
                  deps.password = ref.apps.app-db-login;
                };
                app-db-login = {
                  package = secretRefPackage;
                  config = { inherit keys; };
                };
              };
            };
        };
      cluster = withRef [
        "username"
        "password"
      ];
      ms = manifests cluster;
      secrets = map (m: "${m.metadata.namespace}/${m.metadata.name}") (
        builtins.filter (m: m.metadata.namespace != "stackgres-system") (ofKind "Secret" ms)
      );
      imported = map (m: "${m.metadata.namespace}/${m.metadata.annotations.${kixKeys.importName}}") (
        builtins.filter (m: m.metadata.annotations.${kixKeys.importKind} or null == "Secret") (
          ofKind "PackageInstance" ms
        )
      );
      job = byName "app-db-apps-bootstrap" (ofKind "Job" ms);
      newPassword =
        (lib.findFirst (e: e.name == "NEW_PASSWORD") null
          (builtins.head job.spec.template.spec.containers).env
        ).valueFrom.secretKeyRef;
      credentialsName = builtins.unsafeDiscardStringContext cluster.instances.apps.app-db.raw.root.out.credentials.out.name;
    in
    (
      newPassword == {
        name = "app-db-apps-bootstrap-password";
        key = "password";
      }
      && job.metadata.namespace == "data"
      && builtins.elem "data/app-db-apps-bootstrap-password" imported
      && builtins.elem "apps/app-db-login" imported
      && credentialsName == "app-db-login"
      && !(builtins.elem "apps/app-db-credentials" secrets)
      && !(builtins.elem "data/app-db-apps-bootstrap-password" secrets)
      && evalFails (withRef [ "password" ])
    )
    || throw "stackgres-database secret-ref password: ${
      builtins.toJSON {
        inherit
          secrets
          imported
          newPassword
          credentialsName
          ;
      }
    }";

  stackgres-resolve-postgres =
    let
      resolve =
        version:
        releaseTable.resolvePostgres {
          inherit (import ../../core/error.nix { inherit lib; }) fail;
          inherit version;
          registry = "quay.io";
          operatorTag = releaseTable.release;
        };
      fails = version: !(builtins.tryEval (builtins.deepSeq (resolve version) true)).success;
      pg16 = resolve "16";
    in
    (
      pg16.minor == "16.16"
      && pg16.images.patroni == "quay.io/ongres/patroni:v4.1.6-pg16.16-build-6.61"
      && (resolve "17.6").images.postgresUtil == "quay.io/ongres/postgres-util:v17.6-build-6.44"
      && fails "latest"
      && fails "19"
      && fails "17.1"
      && fails "12"
      && fails "12.22"
    )
    || throw "resolvePostgres: ${builtins.toJSON pg16}";

  # kubectl follows the API server's minor within one, else the newest.
  stackgres-kubectl-images =
    let
      images =
        k8sVersion:
        releaseTable.kubectlImages {
          registry = "quay.io";
          inherit k8sVersion;
        };
    in
    (
      images "1.34" == [ "quay.io/ongres/kubectl:v1.33.13-build-6.61" ]
      && images "v1.37.2-gke.100" == [ "quay.io/ongres/kubectl:v1.38.0-build-6.61" ]
      && images "1.10" == [ "quay.io/ongres/kubectl:v1.38.0-build-6.61" ]
      && builtins.length (images null) == 8
    )
    || throw "kubectlImages: ${builtins.toJSON (images "1.34")}";

  # The object storage's refusals: S3 bucket names and selectors the type
  # does not read; a malformed endpoint and an in-cluster store on another
  # type fail the build.
  stackgres-object-storage-refusals =
    let
      got = failedMessages {
        package = objectStoragePackage;
        instanceName = "backups";
        config = {
          type = "s3";
          bucket = "Backups..x";
          credentialKeys.serviceAccountJSON = "json";
        };
      };
      # Without an enforcer nothing reads the port, so the test reads it.
      portOf =
        objectStorage:
        (sgCluster {
          inherit objectStorage;
          config.backups = [ { } ];
        }).instances.data.backups.raw.root.out.worldEgressPort;
      fails = objectStorage: !(builtins.tryEval (portOf objectStorage)).success;
    in
    (
      says ''bucket "Backups..x" is not a valid S3 bucket name: it must use only lowercase letters'' got
      && says "it contains two adjacent dots" got
      && says ''credentialKeys sets serviceAccountJSON, which type "s3" does not read. Remove it.'' got
      && fails (storage // { extraSpec.s3Compatible.endpoint = "s3.example.com"; })
      && portOf (storage // { extraSpec.s3Compatible.endpoint = "https://s3.example.com:9443"; }) == 9443
      && portOf (storage // { extraSpec.s3Compatible.endpoint = "http://s3.example.com"; }) == 80
      && portOf storage == 443
    )
    || throw "stackgres-object-storage refusals: ${builtins.toJSON got}";

  # The rules select on the PodMonitor's job and render only with a
  # prometheus dependency, metrics on, and the exporter sidecar on, which
  # either of two extraSpec keys turns off. The replication rules need more
  # than one instance, WAL archiving needs `backups`, and a standby cluster
  # (`extraSpec.replicateFrom`) gets no StackGresClusterNoPrimary.
  stackgres-cluster-alerts =
    let
      withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
      rulesOf =
        args:
        alertRulesOf "PrometheusRule" "postgres" (
          manifests (sgCluster ({ extra = withPrometheus; } // args))
        );
      one = rulesOf { config.instances = 1; };
      two = rulesOf { config.instances = 2; };
      backedUp = rulesOf {
        config.backups = [ { compression = "zstd"; } ];
        objectStorage = storage;
      };
      standby = rulesOf {
        config.extraSpec.replicateFrom.instance.external = {
          host = "primary.example.com";
          port = 5432;
        };
      };
      replication = [
        "StackGresClusterMultiplePrimaries"
        "StackGresStandbysNotStreaming"
        "StackGresReplicationLagHigh"
      ];
      hasAll = names: rules: lib.all (n: rules ? ${n}) names;
      hasNone = names: rules: !lib.any (n: rules ? ${n}) names;
    in
    (
      allSelect ''namespace="data",job="data/postgres"'' two
      && allSelect ''namespace="data",job="data/postgres"'' backedUp
      && one ? StackGresClusterDown
      && one ? StackGresClusterNoPrimary
      && hasNone replication one
      && hasAll replication two
      && !(two ? StackGresWALArchivingFailing)
      && backedUp ? StackGresWALArchivingFailing
      && standby ? StackGresClusterDown
      && !(standby ? StackGresClusterNoPrimary)
      && rulesOf { extra = { }; } == null
      && rulesOf { config.metrics.enabled = false; } == null
      && rulesOf { config.extraSpec.pods.disableMetricsExporter = true; } == null
      && rulesOf { config.extraSpec.configurations.observability.disableMetrics = true; } == null
    )
    || throw "stackgres-cluster alerts: one ${builtins.toJSON (builtins.attrNames one)}, two ${builtins.toJSON (builtins.attrNames two)}, backups ${builtins.toJSON (builtins.attrNames backedUp)}";

  # SGDbOps and SGBackup Job pods reach DNS and the API server, SGDbOps Jobs
  # reach PostgreSQL on 5432, and the PostgreSQL pods admit them. Without an
  # enforcer the package writes none of these policies.
  stackgres-cluster-job-policies =
    let
      policies = ofKind "CiliumNetworkPolicy" (
        manifests (sgCluster {
          extra = netpolOn;
        })
      );
      dbOps = byName "postgres-dbops-egress" policies;
      backup = byName "postgres-backup-job-egress" policies;
      ingress = byName "postgres-operand-ingress" policies;
      operandSelector = {
        app = "StackGresCluster";
        "stackgres.io/cluster-name" = "postgres";
      };
      stubRules = p: map (r: r.stubRule or null) p.spec.egress;
      plain = ofKind "CiliumNetworkPolicy" (manifests (sgCluster { }));
    in
    (
      dbOps.spec.endpointSelector.matchLabels == {
        app = "StackGresDbOps";
      }
      &&
        stubRules dbOps == [
          "dns-egress"
          "apiserver-egress"
          "service-egress"
        ]
      && (lib.last dbOps.spec.egress).selector == operandSelector
      && map (p: p.port) (lib.last dbOps.spec.egress).ports == [ 5432 ]
      && backup.spec.endpointSelector.matchLabels == { app = "StackGresBackup"; }
      &&
        stubRules backup == [
          "dns-egress"
          "apiserver-egress"
        ]
      && builtins.any (
        r: (r.callerSelector or null) == { app = "StackGresDbOps"; } && map (p: p.port) r.ports == [ 5432 ]
      ) ingress.spec.ingress
      && plain == [ ]
    )
    || throw "stackgres-cluster job policies: ${builtins.toJSON { inherit dbOps backup; }}";

  # The operator's rules select its metrics Service, which serves Quarkus's
  # /q/metrics, and need a prometheus dependency and metrics.enabled.
  stackgres-operator-alerts =
    let
      withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
      msOf = args: manifests (sgCluster ({ extra = withPrometheus; } // args));
      rulesOf = args: alertRulesOf "PrometheusRule" "stackgres-operator" (msOf args);
      rules = rulesOf { };
      monitor = byName "stackgres-operator" (ofKind "ServiceMonitor" (msOf { }));
    in
    (
      allSelect ''namespace="stackgres-system",service="stackgres-operator-metrics"'' rules
      &&
        builtins.attrNames rules == [
          "StackGresOperatorDown"
          "StackGresOperatorReconcileErrors"
        ]
      && (builtins.head monitor.spec.endpoints).path == "/q/metrics"
      && rulesOf { extra = { }; } == null
      && rulesOf { operatorConfig.metrics.enabled = false; } == null
    )
    || throw "stackgres-operator alerts: ${
      builtins.toJSON (if rules == null then null else builtins.attrNames rules)
    }";
}
