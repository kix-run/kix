# Tests for kix/packages/experimental/clickhouse-keeper, clickhouse-cluster, and
# clickhouse: the contract's replicas and replicaHosts fields, the refusals of an even Keeper
# quorum, of a cluster with no memory limit, and of a user field in the
# operator's removed k8s_secret_ syntax, Keeper's and the servers'
# placement at availability `node`, the health check's
# addresses for each replica, Keeper's metrics endpoint, and the alert
# rules of the operator, Keeper, and both server packages and what each
# rule is gated on, and clickhouse-database's refusal of the removed
# password options and its two routes for the `password` dependency.
# The operator runs in `clickhouse-system`, Keeper and the servers in `db`,
# the prometheus stub in `monitoring`.
# tryEval drops a throw's message, so each refusal is checked with
# evalFails beside a passing control.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  dataVersionsOf,
  evalFails,
  kixKeys,
  kixlib,
  alertRulesOf,
  allSelect,
  prometheusStub,
  storageClassImport,
  ...
}:

let
  operatorPackage = import ../../../packages/experimental/clickhouse-operator;
  keeperPackage = import ../../../packages/experimental/clickhouse-keeper;
  clusterPackage = import ../../../packages/experimental/clickhouse-cluster;
  secretPackage = import ../../../packages/stable/secret;
  secretRefPackage = import ../../../packages/stable/secret-ref;
  barePackage = import ../../../packages/experimental/clickhouse;
  pvcPackage = import ../../../packages/stable/persistent-volume-claim;
  databasePackage = import ../../../packages/experimental/clickhouse-database;

  withPrometheus = {
    instances.monitoring.prometheus.package = prometheusStub;
  };

  # `modules` are added to the cluster, such as withPrometheus.
  replicated =
    {
      operatorConfig ? { },
      keeperConfig ? { },
      clusterConfig ? { },
      modules ? [ ],
    }:
    mkCluster (
      [
        {
          instances.clickhouse-system = {
            clickhouse-operator = {
              package = operatorPackage;
              config = operatorConfig;
            };
            clickhouse-operator-credentials = {
              package = secretPackage;
              aliases = [ "credentials" ];
              config.stringData = {
                username = "clickhouse_operator";
                password = "test-operator";
              };
            };
          };
          instances.db = {
            keeper = {
              package = keeperPackage;
              config = keeperConfig;
            };
            ch = {
              package = clusterPackage;
              config = clusterConfig;
            };
            ch-credentials = {
              package = secretPackage;
              aliases = [ "credentials" ];
              config.stringData.password = "test-admin";
            };
          };
        }
      ]
      ++ modules
    );

  # The single-node package `ch` in `db`, with its claim and credentials.
  bare =
    {
      config ? { },
      modules ? [ ],
    }:
    mkCluster (
      [
        {
          instances.db = {
            ch = {
              package = barePackage;
              inherit config;
            };
            storage = {
              package = pvcPackage;
              config = {
                size = "1Gi";
                storageClassName = "standard";
              };
            };
            standard-class = storageClassImport "standard";
            credentials = {
              package = secretPackage;
              aliases = [ "credentials" ];
              config.stringData.password = "test-admin";
            };
          };
        }
      ]
      ++ modules
    );

  # `bare` with a clickhouse-database `app-db` in `apps` on `ch`, with
  # `password` as its password dependency `app-db-password` unless that is
  # null.
  withDatabase =
    {
      config ? { },
      password ? {
        package = secretPackage;
        config = {
          source = ./clickhouse.nix;
          keys = [ "password" ];
        };
      },
    }:
    bare {
      modules = [
        (
          { ref, ... }:
          {
            instances.apps = {
              app-db = {
                package = databasePackage;
                deps = {
                  clickhouse = ref.db.ch;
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
          }
        )
      ];
    };

  rulesOf = cluster: alertRulesOf "PrometheusRule" "ch" (manifests cluster);

  keeperReplicas =
    cluster:
    (builtins.head (ofKind "ClickHouseKeeperInstallation" (manifests cluster)))
    .spec.configuration.clusters;
in
{
  # One replica and odd counts render; an even count is refused.
  clickhouse-keeper-even-replicas =
    let
      withReplicas = n: replicated { keeperConfig.replicas = n; };
    in
    (
      (builtins.head (keeperReplicas (withReplicas 1))).layout.replicasCount == 1
      && (builtins.head (keeperReplicas (withReplicas 3))).layout.replicasCount == 3
      && evalFails (withReplicas 2)
      && evalFails (withReplicas 4)
    )
    || throw "clickhouse-keeper: an even replica count rendered, or an odd one was refused";

  # The servers and Keepers run as the image's user, with no Kubernetes token.
  clickhouse-pods-run-as-101 =
    let
      podOf =
        kind:
        (builtins.head
          (builtins.head (ofKind kind (manifests (replicated { })))).spec.templates.podTemplates
        ).spec;
      pods = map podOf [
        "ClickHouseInstallation"
        "ClickHouseKeeperInstallation"
      ];
    in
    lib.all (
      pod:
      pod.securityContext.runAsUser == 101
      && pod.securityContext.fsGroup == 101
      && !pod.automountServiceAccountToken
      && (builtins.head pod.containers).securityContext.capabilities.drop == [ "ALL" ]
    ) pods
    || throw "pods: ${builtins.toJSON pods}";

  # At `node` each Keeper replica gets a node of its own, through the hard
  # hostname spread and no anti-affinity rule of its own, and the operator's
  # budget lets one replica go at a time. One replica gets no spread.
  clickhouse-keeper-placement =
    let
      keeperOf = cluster: builtins.head (ofKind "ClickHouseKeeperInstallation" (manifests cluster));
      podSpecOf = cluster: (builtins.head (keeperOf cluster).spec.templates.podTemplates).spec;
      three = replicated { };
      one = replicated { keeperConfig.replicas = 1; };
      spec3 = podSpecOf three;
      hostSpread = builtins.filter (
        c: c.topologyKey == "kubernetes.io/hostname"
      ) spec3.topologySpreadConstraints;
    in
    (
      builtins.length hostSpread == 1
      && (builtins.head hostSpread).whenUnsatisfiable == "DoNotSchedule"
      && (builtins.head hostSpread).maxSkew == 1
      && (builtins.head hostSpread) ? minDomains
      && !(spec3 ? affinity)
      && (builtins.head (keeperReplicas three)).pdbMaxUnavailable == 1
      && !((podSpecOf one) ? topologySpreadConstraints)
    )
    || throw "clickhouse-keeper placement: ${builtins.toJSON spec3}";

  # Where pods have no owner, the operators write no budget, since theirs
  # would let no pod go. Kix's own say how many must stay: one server of two,
  # two Keepers of three.
  clickhouse-budgets-without-pod-owners =
    let
      cluster = replicated { modules = [ { cluster.capabilities.podOwners = false; } ]; };
      managed =
        lib.concatMap
          (
            kind:
            map (c: c.pdbManaged or null)
              (builtins.head (ofKind kind (manifests cluster))).spec.configuration.clusters
          )
          [
            "ClickHouseInstallation"
            "ClickHouseKeeperInstallation"
          ];
      budgets = ofKind "PodDisruptionBudget" (manifests cluster);
      stay = lib.sort builtins.lessThan (
        map (b: b.spec.minAvailable or null) (
          builtins.filter (
            b: lib.any (lib.hasInfix "altinity.com") (builtins.attrNames b.spec.selector.matchLabels)
          ) budgets
        )
      );
    in
    (
      managed == [
        "no"
        "no"
      ]
      &&
        stay == [
          1
          2
        ]
    )
    || throw "managed ${builtins.toJSON managed}, stay ${builtins.toJSON stay}";

  # At `node` each ClickHouse server replica gets a node of its own through
  # the hard hostname spread, with no podDistribution rule of the
  # operator's. One replica gets no spread.
  clickhouse-cluster-placement =
    let
      templateOf =
        cluster:
        builtins.head (builtins.head (ofKind "ClickHouseInstallation" (manifests cluster)))
          .spec.templates.podTemplates;
      two = templateOf (replicated { });
      one = templateOf (replicated {
        clusterConfig.replicas = 1;
      });
      hostSpread = builtins.filter (
        c: c.topologyKey == "kubernetes.io/hostname"
      ) two.spec.topologySpreadConstraints;
    in
    (
      builtins.length hostSpread == 1
      && (builtins.head hostSpread).whenUnsatisfiable == "DoNotSchedule"
      && !(two ? podDistribution)
      && !(one.spec ? topologySpreadConstraints)
    )
    || throw "clickhouse-cluster placement: ${builtins.toJSON two}";

  # At `zone` each Keeper and server replica needs a zone of its own: three
  # Keeper replicas on two zones, or three servers, are refused ([K1040]).
  clickhouse-zone-fit =
    let
      zones = names: {
        cluster.capabilities.multiNode = true;
        cluster.capabilities.availabilityZones = names;
      };
      two = zones [
        "a"
        "b"
      ];
      three = zones [
        "a"
        "b"
        "c"
      ];
    in
    (
      evalFails (replicated {
        modules = [ two ];
      })
      && !evalFails (replicated {
        modules = [ two ];
        keeperConfig.replicas = 1;
      })
      && evalFails (replicated {
        modules = [ two ];
        keeperConfig.replicas = 1;
        clusterConfig.replicas = 3;
      })
      && !evalFails (replicated {
        modules = [ three ];
      })
    )
    || throw "clickhouse zone fit: more replicas than zones built, or a fitting count was refused";

  # extraSpec cannot name a pod template other than the package's, which
  # carries the spread: the operator would fall back to its own default
  # template, with no spread.
  clickhouse-templates-locked =
    let
      node = {
        cluster.capabilities.multiNode = true;
        cluster.availability.default = "node";
      };
      at =
        keeperConfig: clusterConfig:
        replicated {
          modules = [ node ];
          inherit keeperConfig clusterConfig;
        };
    in
    (
      !evalFails (at { } { })
      && evalFails (at { } { extraSpec.defaults.templates.podTemplate = "elsewhere"; })
      && evalFails (at { extraSpec.defaults.templates.podTemplate = "elsewhere"; } { })
      && evalFails (
        at { } {
          extraSpec = {
            templates.hostTemplates = [
              {
                name = "h";
                spec.templates.podTemplate = "elsewhere";
              }
            ];
            defaults.templates.hostTemplate = "h";
          };
        }
      )
      && evalFails (at { } { extraSpec.useTemplates = [ { name = "no-spread"; } ]; })
      && evalFails (at { extraSpec.useTemplates = [ { name = "no-spread"; } ]; } { })
    )
    || throw "clickhouse templates: an extraSpec that names another pod template built";

  # Both server packages publish the version the image tag names, and
  # refuse a tag that names none.
  clickhouse-version-from-image-tag =
    let
      recordOf = cluster: byName "ch" (ofKind "PackageInstance" (manifests cluster));
      tagged = tag: { image = { inherit tag; }; };
    in
    (
      (recordOf (bare {
        config = tagged "25.8.4.13";
      })).spec.version == "25.8.4.13"
      &&
        (recordOf (replicated {
          clusterConfig = tagged "25.8.4.13";
        })).spec.version == "25.8.4.13"
      && evalFails (bare {
        config = tagged "latest";
      })
      && evalFails (replicated {
        clusterConfig = tagged "latest";
      })
    )
    || throw "clickhouse: the record does not carry the image tag's version, or `latest` rendered";

  # The default memory limit renders; removing it is refused.
  clickhouse-cluster-memory-limit =
    (
      ofKind "ClickHouseInstallation" (manifests (replicated { })) != [ ]
      && evalFails (replicated {
        clusterConfig.resources.limits.memory = null;
      })
    )
    || throw "clickhouse-cluster: a cluster with no memory limit rendered, or the default was refused";

  # A user field in the k8s_secret_ syntax, flat or nested, is refused.
  # The same user with valueFrom.secretKeyRef renders.
  clickhouse-operator-removed-secret-ref =
    let
      withUsers =
        users:
        replicated {
          clusterConfig.extraSpec.configuration.users = users;
        };
    in
    (
      evalFails (withUsers {
        "alice/k8s_secret_password" = "alice-secret/password";
      })
      && evalFails (withUsers {
        alice.k8s_secret_env_password = "alice-secret/password";
      })
      &&
        ofKind "ClickHouseInstallation" (
          manifests (withUsers {
            "alice/password".valueFrom.secretKeyRef = {
              name = "alice-secret";
              key = "password";
            };
          })
        ) != [ ]
    )
    || throw "clickhouse-operator: a k8s_secret_ user field rendered, or valueFrom was refused";

  # The health check reaches each replica through the operator's
  # per-replica Service, and extraSpec may not rename those Services.
  clickhouse-cluster-replica-urls =
    let
      cluster = replicated {
        clusterConfig = {
          replicas = 3;
          clusterName = "analytics";
        };
      };
      job = byName "ch-health" (ofKind "Job" (manifests cluster));
      env = builtins.listToAttrs (
        map (e: {
          inherit (e) name;
          value = e.value or null;
        }) (builtins.head job.spec.template.spec.containers).env
      );
      urls = lib.splitString " " env.CLICKHOUSE_REPLICA_URLS;
    in
    (
      map (u: builtins.head (lib.splitString "." (lib.removePrefix "http://" u))) urls == [
        "chi-ch-analytics-0-0"
        "chi-ch-analytics-0-1"
        "chi-ch-analytics-0-2"
      ]
      && builtins.all (lib.hasSuffix ":8123") urls
      && evalFails (replicated {
        clusterConfig.extraSpec.templates.serviceTemplates = [ { name = "x"; } ];
      })
    )
    || throw "clickhouse-cluster replica urls: ${env.CLICKHOUSE_REPLICA_URLS or "unset"}";

  # The single-node rules select on the Service. They render only with a
  # prometheus dependency, metrics on, and the server's `prometheus`
  # fragment in place. ClickHouseMemoryNearLimit needs a memory cap above 0,
  # which a ratio of 0 removes, and the replication rules never render on
  # one replica.
  clickhouse-alerts =
    let
      on = rulesOf (bare {
        modules = [ withPrometheus ];
      });
      noCap = rulesOf (bare {
        config.serverConfig.memory.max_server_memory_usage_to_ram_ratio = 0;
        modules = [ withPrometheus ];
      });
    in
    (
      allSelect ''namespace="db",service="ch"'' on
      && on ? ClickHouseDown
      && on ? ClickHouseMemoryNearLimit
      && !(on ? ClickHouseReplicationLag)
      && noCap ? ClickHouseDown
      && !(noCap ? ClickHouseMemoryNearLimit)
      && rulesOf (bare { }) == null
      &&
        rulesOf (bare {
          config.metrics.enabled = false;
          modules = [ withPrometheus ];
        }) == null
      &&
        rulesOf (bare {
          config.serverConfig.prometheus = null;
          modules = [ withPrometheus ];
        }) == null
      &&
        rulesOf (bare {
          config.serverConfig.prometheus.prometheus = null;
          modules = [ withPrometheus ];
        }) == null
    )
    || throw "clickhouse alerts: ${builtins.toJSON (builtins.attrNames on)}";

  # The cluster's rules select on the PodMonitor's job. The lag and fetch
  # rules render only with more than one replica, and nothing renders
  # without a prometheus dependency, with metrics off, or with a null
  # `prometheus` fragment.
  clickhouse-cluster-alerts =
    let
      with' =
        clusterConfig:
        rulesOf (replicated {
          inherit clusterConfig;
          modules = [ withPrometheus ];
        });
      one = with' { replicas = 1; };
      two = with' { replicas = 2; };
    in
    (
      allSelect ''namespace="db",job="db/ch"'' two
      && two ? ClickHouseReplicationLag
      && two ? ClickHouseReplicatedFetchesFailing
      && lib.hasSuffix "> 300" two.ClickHouseReplicationLag.expr
      && one ? ClickHouseDown
      && !(one ? ClickHouseReplicationLag)
      && !(one ? ClickHouseReplicatedFetchesFailing)
      &&
        rulesOf (replicated {
          clusterConfig.replicas = 2;
        }) == null
      &&
        with' {
          replicas = 2;
          metrics.enabled = false;
        } == null
      &&
        with' {
          replicas = 2;
          serverConfig.prometheus = null;
        } == null
    )
    || throw "clickhouse-cluster alerts: one ${builtins.toJSON (builtins.attrNames one)}, two ${builtins.toJSON (builtins.attrNames two)}";

  # A scrape by port number finds only a port the container declares, and the
  # operator declares ClickHouse's and Keeper's own ports only. The servers
  # declare none once their metrics endpoint is removed.
  clickhouse-metrics-ports-declared =
    let
      declared =
        kind: ms:
        map (p: p.containerPort) (
          (builtins.head (builtins.head (builtins.head (ofKind kind ms)).spec.templates.podTemplates)
          .spec.containers).ports or [ ]
        );
      scraped =
        name: ms: map (e: e.portNumber) (byName name (ofKind "PodMonitor" ms)).spec.podMetricsEndpoints;
      on = manifests (replicated {
        modules = [ withPrometheus ];
      });
      off = manifests (replicated {
        clusterConfig.serverConfig.prometheus = null;
      });
      found = {
        keeper = declared "ClickHouseKeeperInstallation" on;
        servers = declared "ClickHouseInstallation" on;
        serversOff = declared "ClickHouseInstallation" off;
      };
    in
    (
      found == {
        keeper = scraped "keeper" on;
        servers = scraped "ch" on;
        serversOff = [ ];
      }
    )
    || throw "clickhouse metrics ports: the containers declare ${builtins.toJSON found}";

  # The monitors do not wait for the servers and Keeper to be ready. The down
  # alert would otherwise fire during a slow rollout, because the alert rules
  # wait for neither and find no `up` series until the monitor exists.
  clickhouse-monitors-do-not-wait-for-pods =
    let
      cluster = replicated { modules = [ withPrometheus ]; };
      waits =
        instance: part:
        lib.hasInfix
          (builtins.unsafeDiscardStringContext cluster.instances.db.${instance}.raw.${part}.out.identityHash)
          (byName instance (ofKind "PodMonitor" (manifests cluster)))
          .metadata.annotations.${kixKeys.dependsOn};
      found = {
        servers = waits "ch" "installation";
        keeper = waits "keeper" "keeper";
      };
    in
    found == {
      servers = false;
      keeper = false;
    }
    || throw "clickhouse monitors: these wait for their pods to be ready: ${builtins.toJSON found}";

  # The contract requires `replicas` as a string of digits from 1: missing,
  # an integer, and "0" each give one problem; "2" gives none.
  clickhouse-contract-replicas =
    let
      contract = (import ../../../contracts { inherit lib; }).experimental.clickhouse;
      replicasProblems = out: builtins.filter (p: lib.hasPrefix "replicas " p) (contract.problems out);
    in
    (
      builtins.length (replicasProblems { }) == 1
      &&
        builtins.length (replicasProblems {
          replicas = 1;
        }) == 1
      &&
        builtins.length (replicasProblems {
          replicas = "0";
        }) == 1
      && replicasProblems { replicas = "2"; } == [ ]
    )
    || throw "clickhouse contract replicas: ${builtins.toJSON (replicasProblems { })}";

  # The contract requires `replicaHosts` as a non-empty list of strings:
  # missing, empty, and a non-string entry each give one problem.
  clickhouse-contract-replica-hosts =
    let
      contract = (import ../../../contracts { inherit lib; }).experimental.clickhouse;
      hostProblems = out: builtins.filter (p: lib.hasPrefix "replicaHosts " p) (contract.problems out);
    in
    (
      builtins.length (hostProblems { }) == 1
      &&
        builtins.length (hostProblems {
          replicaHosts = [ ];
        }) == 1
      &&
        builtins.length (hostProblems {
          replicaHosts = [ 1 ];
        }) == 1
      &&
        hostProblems {
          replicaHosts = [
            "a"
            "b"
          ];
        } == [ ]
    )
    || throw "clickhouse contract replicaHosts: ${builtins.toJSON (hostProblems { })}";

  # The operator's rules select its metrics Service and need a prometheus
  # dependency and metrics.enabled.
  clickhouse-operator-alerts =
    let
      operatorRules = cluster: alertRulesOf "PrometheusRule" "clickhouse-operator" (manifests cluster);
      rules = operatorRules (replicated {
        modules = [ withPrometheus ];
      });
    in
    (
      allSelect ''namespace="clickhouse-system",service="clickhouse-operator-metrics"'' rules
      &&
        builtins.attrNames rules == [
          "ClickHouseOperatorDown"
          "ClickHouseOperatorReconcileAborted"
        ]
      && operatorRules (replicated { }) == null
      &&
        operatorRules (replicated {
          operatorConfig.metrics.enabled = false;
          modules = [ withPrometheus ];
        }) == null
    )
    || throw "clickhouse-operator alerts: ${
      builtins.toJSON (if rules == null then null else builtins.attrNames rules)
    }";

  # Keeper serves metrics on 7000 through its CHK settings. Its rules select
  # the PodMonitor's job; the follower rule and the follower branch of the
  # quorum rule need more than one replica; nothing renders without a
  # prometheus dependency or with metrics off.
  clickhouse-keeper-alerts =
    let
      keeperOf =
        keeperConfig: modules:
        manifests (replicated {
          inherit keeperConfig modules;
        });
      keeperRules = ms: alertRulesOf "PrometheusRule" "keeper" ms;
      three = keeperOf { } [ withPrometheus ];
      one = keeperOf { replicas = 1; } [ withPrometheus ];
      rules3 = keeperRules three;
      rules1 = keeperRules one;
      chk = builtins.head (ofKind "ClickHouseKeeperInstallation" three);
      podMonitor = byName "keeper" (ofKind "PodMonitor" three);
    in
    (
      chk.spec.configuration.settings."prometheus/port" == "7000"
      && (builtins.head podMonitor.spec.podMetricsEndpoints).portNumber == 7000
      && allSelect ''namespace="db",job="db/keeper"'' rules3
      &&
        builtins.attrNames rules3 == [
          "ClickHouseKeeperDown"
          "ClickHouseKeeperFollowersNotSynced"
          "ClickHouseKeeperMemorySoftLimit"
          "ClickHouseKeeperQuorumLost"
        ]
      && lib.hasInfix "KeeperSyncedFollowers{namespace=\"db\",job=\"db/keeper\"}) < 1 " rules3.ClickHouseKeeperQuorumLost.expr
      && lib.hasInfix ") < 2 " rules3.ClickHouseKeeperFollowersNotSynced.expr
      && !(rules1 ? ClickHouseKeeperFollowersNotSynced)
      && !(lib.hasInfix "KeeperSyncedFollowers" rules1.ClickHouseKeeperQuorumLost.expr)
      && keeperRules (keeperOf { } [ ]) == null
      && ofKind "PodMonitor" (keeperOf { } [ ]) == [ ]
      && keeperRules (keeperOf { metrics.enabled = false; } [ withPrometheus ]) == null
    )
    || throw "clickhouse-keeper alerts: three ${
      builtins.toJSON (if rules3 == null then null else builtins.attrNames rules3)
    }, one ${builtins.toJSON (if rules1 == null then null else builtins.attrNames rules1)}";

  # The bootstrap Job gets the address of each replica, so that it can wait
  # until every one lists all of them.
  clickhouse-database-waits-for-every-replica =
    let
      cluster = replicated {
        clusterConfig.replicas = 3;
        modules = [
          (
            { ref, ... }:
            {
              instances.apps = {
                app-db = {
                  package = databasePackage;
                  deps = {
                    clickhouse = ref.db.ch;
                    password = ref.apps.app-db-password;
                  };
                };
                app-db-password = {
                  package = secretPackage;
                  config = {
                    source = ./clickhouse.nix;
                    keys = [ "password" ];
                  };
                };
              };
            }
          )
        ];
      };
      hostsOf =
        cluster:
        let
          job = byName "app-db-apps-bootstrap" (ofKind "Job" (manifests cluster));
          env = (builtins.head job.spec.template.spec.containers).env;
        in
        map (host: builtins.head (lib.splitString "." host)) (
          lib.splitString " " (lib.findFirst (e: e.name == "CH_REPLICA_HOSTS") { value = ""; } env).value
        );
      got = map hostsOf [
        cluster
        (withDatabase { })
      ];
    in
    got == [
      [
        "chi-ch-default-0-0"
        "chi-ch-default-0-1"
        "chi-ch-default-0-2"
      ]
      [ "ch" ]
    ]
    || throw "clickhouse-database replica hosts: ${builtins.toJSON got}";

  # The removed `password`, `passwordSource`, and `passwordHash` options
  # fail the build, and so does a database with no `password` dependency.
  # A packages.secret with a SOPS source fills both Secrets from that file
  # at deploy.
  clickhouse-database-password-refused =
    let
      secretIn = name: byName name (ofKind "Secret" (manifests (withDatabase { })));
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
          passwordSource = ./clickhouse.nix;
          passwordHash = "hash";
        };
      })
      && evalFails (withDatabase {
        password = null;
      })
      && fromSops "app-db-credentials"
      && fromSops "app-db-apps-bootstrap-password"
    )
    || throw "clickhouse-database password: ${builtins.toJSON (secretIn "app-db-credentials")}";

  # The bootstrap Job keeps one name and carries the rerun annotation. A
  # new SOPS file for the password changes the Job's rerun hash, so the
  # deploy runs it again without renaming it.
  clickhouse-database-bootstrap-reruns-on-new-password =
    let
      withSource =
        source:
        withDatabase {
          password = {
            package = secretPackage;
            config = {
              inherit source;
              keys = [ "password" ];
            };
          };
        };
      jobOf = cluster: byName "app-db-apps-bootstrap" (ofKind "Job" (manifests cluster));
      hashOf = cluster: (jobOf cluster).metadata.annotations.${kixKeys.rerunHash} or null;
      before = withSource ./clickhouse.nix;
      after = withSource ./stackgres.nix;
      job = jobOf before;
    in
    (
      job != null
      && job.metadata.annotations.${kixKeys.rerun} or null == kixlib.keyValues.rerunOnChange
      && hashOf before != null
      && hashOf before != hashOf after
    )
    || throw "clickhouse-database bootstrap rerun: ${
      builtins.toJSON {
        name = job.metadata.name or null;
        annotations = job.metadata.annotations or null;
      }
    }";

  # Two instances for one user on a server are refused, and two users on one
  # database are not.
  clickhouse-database-one-instance-per-user =
    let
      withUsers =
        users:
        bare {
          modules = [
            (
              { ref, ... }:
              {
                instances.apps =
                  lib.mapAttrs (_: user: {
                    package = databasePackage;
                    deps = {
                      clickhouse = ref.db.ch;
                      password = ref.apps.password;
                    };
                    config = {
                      inherit user;
                      database = "app";
                    };
                  }) users
                  // {
                    password = {
                      package = secretPackage;
                      config = {
                        source = ./clickhouse.nix;
                        keys = [ "password" ];
                      };
                    };
                  };
              }
            )
          ];
        };
    in
    (
      evalFails (withUsers {
        one = "app";
        two = "app";
      })
      && !evalFails (withUsers {
        one = "app";
        two = "app_reader";
      })
    )
    || throw "clickhouse-database: a second instance for the same user must be refused";

  # A password from a secret-ref holding `username` and `password` is the
  # credentials Secret. The package renders no Secret of its own, and the
  # Job reads the password from `<instance>-<namespace>-bootstrap-password`
  # in the server's namespace, which the site writes. A secret-ref without
  # `username` fails.
  clickhouse-database-password-secret-ref =
    let
      withRef =
        keys:
        withDatabase {
          password = {
            package = secretRefPackage;
            config = { inherit keys; };
          };
        };
      cluster = withRef [
        "username"
        "password"
      ];
      ms = manifests cluster;
      secrets = map (m: "${m.metadata.namespace}/${m.metadata.name}") (ofKind "Secret" ms);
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
      && job.metadata.namespace == "db"
      && builtins.elem "db/app-db-apps-bootstrap-password" imported
      && builtins.elem "apps/app-db-password" imported
      && credentialsName == "app-db-password"
      && !(builtins.elem "apps/app-db-credentials" secrets)
      && !(builtins.elem "db/app-db-apps-bootstrap-password" secrets)
      && evalFails (withRef [ "password" ])
    )
    || throw "clickhouse-database secret-ref password: ${
      builtins.toJSON {
        inherit
          secrets
          imported
          newPassword
          credentialsName
          ;
      }
    }";

  # ClickHouse Keeper's log cache fits in the default memory limit, and the
  # servers' probes and log tables do not depend on the operator's defaults.
  clickhouse-cluster-runs-long =
    let
      objects = manifests (replicated { });
      one = kind: builtins.head (ofKind kind objects);
      keeper = (one "ClickHouseKeeperInstallation").spec.configuration.settings;
      server = (one "ClickHouseInstallation").spec;
      container = builtins.head (builtins.head server.templates.podTemplates).spec.containers;
      logs = builtins.fromJSON server.configuration.files."config.d/kix-system-logs.yaml";
      operator = lib.findFirst (m: m.data ? "config.yaml") null (ofKind "ConfigMap" objects);
      inherit
        (builtins.head
          (builtins.fromJSON operator.data."config.yaml").clickhouse.configurationRestartPolicy.rules
        )
        rules
        ;
      got = {
        cache = keeper."keeper_server/coordination_settings/latest_logs_cache_size_threshold";
        liveness = container.livenessProbe.tcpSocket.port;
        starts = container.startupProbe.periodSeconds * container.startupProbe.failureThreshold;
        kept = lib.all (table: logs.${table} ? ttl) [
          "background_schedule_pool_log"
          "backup_log"
        ];
        # The server settings are the files `config.d/kix-*.yaml`.
        restarts = lib.elem { "files/config.d/*.yaml" = "yes"; } rules;
      };
    in
    got == {
      cache = "134217728";
      liveness = 8123;
      starts = 600;
      kept = true;
      restarts = true;
    }
    || throw "clickhouse-cluster-runs-long: ${builtins.toJSON got}";

  # Both installations and the single server carry the major.minor of their
  # image. The operator copies the annotations of an
  # installation to its pods, and its config leaves this one out.
  clickhouse-data-version =
    let
      got = {
        keeper = dataVersionsOf (
          manifests (replicated {
            keeperConfig.image.tag = "26.8.81.5";
            clusterConfig.image.tag = "26.8.81.5";
          })
        );
        bare = dataVersionsOf (
          manifests (bare {
            config.image.tag = "26.3.1.2";
          })
        );
        excluded =
          let
            configs = map (m: m.data."config.yaml") (
              builtins.filter (m: (m.data or { }) ? "config.yaml") (
                ofKind "ConfigMap" (manifests (replicated { }))
              )
            );
          in
          (builtins.fromJSON (builtins.head configs)).annotation.exclude;
      };
    in
    got == {
      keeper = {
        "ClickHouseInstallation/ch" = "26.8";
        "ClickHouseKeeperInstallation/keeper" = "26.8";
      };
      bare = {
        "StatefulSet/ch" = "26.3";
      };
      excluded = [ kixKeys.dataVersion ];
    }
    || throw "clickhouse-data-version: ${builtins.toJSON got}";
}
