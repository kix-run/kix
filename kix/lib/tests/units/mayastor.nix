# Tests for kix/packages/experimental/mayastor: where etcd's StorageClass comes from, the
# pool, class, toleration, and resource checks, the zone spread of replicas,
# and the flags and env variables the package owns. Refusals raised by `throw` in the build are
# checked with evalFails beside a control that changes only the refused
# field; refusals raised as package assertions are checked by their text.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  storageClassImport,
  multiZone,
  kixKeys,
  ...
}:

let
  mayastorPackage = import ../../../packages/experimental/mayastor;

  rw = path: {
    inherit path;
    write = true;
  };

  # The I/O engine, CSI node plugin, and HA node agent run on each node.
  approve = {
    privileged = true;
    hostNetwork = true;
    hostPath = [
      (rw "/dev")
      (rw "/sys")
      (rw "/run/udev")
      (rw "/var/lib/kubelet")
      (rw "/var/local/mayastor")
    ];
  };

  # A cluster with the instance mayastor/mayastor. `deps` and `aliases` are
  # functions of `ref`; the default wires etcd's class to an import of
  # local-path in the same namespace.
  clusterWith =
    {
      config ? { },
      deps ? ref: { storageClasses = ref.mayastor.local-path; },
      aliases ? null,
      importClass ? "local-path",
      extra ? { },
    }:
    mkCluster [
      (
        { ref, ... }:
        {
          instances.mayastor = {
            local-path = storageClassImport importClass;
            # The class the named-class cases give etcd.
            local-class = storageClassImport "local";
            mayastor = {
              package = mayastorPackage;
              inherit config approve;
              deps = deps ref;
            }
            // lib.optionalAttrs (aliases != null) { inherit aliases; };
          };
        }
      )
      extra
    ];

  builds = cluster: !(evalFails cluster);
  ms = manifests;
  daemonSet = name: cluster: byName "mayastor-${name}" (ofKind "DaemonSet" (ms cluster));
  deployment = name: cluster: byName "mayastor-${name}" (ofKind "Deployment" (ms cluster));
  etcdOf = cluster: byName "mayastor-etcd" (ofKind "StatefulSet" (ms cluster));
  etcdClass =
    cluster: (builtins.head (etcdOf cluster).spec.volumeClaimTemplates).spec.storageClassName;
  containerArgs =
    workload: container:
    (lib.findFirst (c: c.name == container) { args = [ ]; } workload.spec.template.spec.containers)
    .args;

  pool = node: disk: {
    inherit node;
    disks = [ disk ];
  };

  # The package's `assertions` called directly with a config evaluated
  # against its options. tryEval drops a throw's message, so this is how the
  # tests read the message text. `deps` stands in for resolved dependencies.
  mayastorAt =
    availability:
    mayastorPackage {
      scope = {
        instanceName = "mayastor";
        namespaceName = "mayastor";
      };
      inherit lib availability;
      kix = kixlib;
    };
  mayastor = mayastorAt "node";
  configOf =
    config:
    eval.evaluateInstanceConfig {
      packageOptions = mayastor.options;
      instCfg.config.imports = [ config ];
      namespaceName = "mayastor";
      instanceName = "mayastor";
    };
  failedMessages =
    {
      config,
      deps ? { },
    }:
    map (a: a.message) (
      builtins.filter (a: !a.assertion) (
        mayastor.assertions {
          config = configOf config;
          inherit deps;
          clusterConfig.cluster.capabilities = { };
        }
      )
    );
  # True when one of `messages` contains every fragment.
  someMessageHas =
    fragments: messages: builtins.any (m: builtins.all (f: lib.hasInfix f m) fragments) messages;

  # An environment that runs its own snapshot controller, as an import that
  # answers the snapshotController role with the VolumeSnapshotClass CRD.
  snapshotEnvironment = {
    cluster.roles.snapshotController = {
      binding = "exclusive";
      provider = "test-snapshot-controller";
    };
    instances.kube-system.platform-snapshot-controller.package = eval.mkImport {
      roles = [ "snapshotController" ];
      crds = [
        {
          group = "snapshot.storage.k8s.io";
          kind = "VolumeSnapshotClass";
          plural = "volumesnapshotclasses";
          version = "v1";
          crdScope = "Cluster";
        }
      ];
    };
  };
in
{
  # `kubectl mayastor` finds the REST API's Service and its pod by this label,
  # and the port by name.
  mayastor-rest-service-has-the-label-of-the-kubectl-plugin =
    let
      service = byName "mayastor-api-rest" (ofKind "Service" (ms (clusterWith { })));
      pod = (deployment "api-rest" (clusterWith { })).spec.template;
    in
    (
      service.metadata.labels.app == "api-rest"
      && pod.metadata.labels.app == "api-rest"
      &&
        map (p: p.name) service.spec.ports == [
          "http"
          "https"
        ]
    )
    || throw "service and pod: ${builtins.toJSON { inherit service pod; }}";

  # Every pod takes the class of deps.priorityClass. Without it they keep
  # Kubernetes' two system classes.
  mayastor-priority-class =
    let
      classesOf =
        cluster:
        lib.unique (
          map (w: w.spec.template.spec.priorityClassName or null) (
            lib.concatMap (kind: ofKind kind (ms cluster)) [
              "DaemonSet"
              "Deployment"
              "StatefulSet"
            ]
          )
        );
      plain = classesOf (clusterWith { });
      wired = classesOf (clusterWith {
        deps = ref: {
          storageClasses = ref.mayastor.local-path;
          priorityClass = ref.mayastor.evicts-nothing;
        };
        extra.instances.mayastor.evicts-nothing = {
          package = import ../../../packages/stable/priority-class;
          config = {
            value = 1000000000;
            preemptionPolicy = "Never";
          };
        };
      });
    in
    (
      builtins.sort builtins.lessThan plain == [
        "system-cluster-critical"
        "system-node-critical"
      ]
      && wired == [ "evicts-nothing" ]
    )
    || throw "priority classes: ${builtins.toJSON { inherit plain wired; }}";

  # The plain instance: etcd on the imported class, the headless Service
  # named by the StatefulSet, io-engine
  # on the engine label, and the control plane on a read-only root.
  mayastor-builds-with-imported-etcd-class =
    let
      c = clusterWith { };
      ioEngine = daemonSet "io-engine" c;
      readOnly =
        name:
        builtins.all (ct: ct.securityContext.readOnlyRootFilesystem or false)
          (deployment name c).spec.template.spec.containers;
    in
    (
      etcdClass c == "local-path"
      && (etcdOf c).spec.serviceName == "mayastor-etcd-headless"
      &&
        ioEngine.spec.template.spec.nodeSelector == {
          "openebs.io/engine" = "mayastor";
          "kubernetes.io/arch" = "amd64";
        }
      && ioEngine.spec.updateStrategy.type == "OnDelete"
      && builtins.all readOnly [
        "agent-core"
        "api-rest"
        "operator-diskpool"
        "csi-controller"
      ]
    )
    || throw "plain mayastor instance: etcd class ${etcdClass c}, io-engine selector ${builtins.toJSON ioEngine.spec.template.spec.nodeSelector}";

  # A set ioEngine.nodeSelector replaces the engine label as a whole.
  mayastor-io-engine-node-selector-replaces-default =
    let
      selector =
        (daemonSet "io-engine" (clusterWith {
          config.ioEngine.nodeSelector."example.com/storage" = "nvme";
        })).spec.template.spec.nodeSelector;
    in
    selector == {
      "example.com/storage" = "nvme";
      "kubernetes.io/arch" = "amd64";
    }
    || throw "io-engine selector with ioEngine.nodeSelector set: ${builtins.toJSON selector}";

  # etcd's class (etcd.nix, "The class of the members' volumes"). Each
  # refusal has a control that differs from it in one field and builds.
  mayastor-etcd-class-checks =
    let
      cases = {
        # The instance answers storageClasses through its own alias and no
        # explicit dependency is wired. The resolver skips the instance
        # itself, so nothing else provides the class.
        aliasOnly = evalFails (clusterWith {
          aliases = [
            "storageClasses"
            "mayastor"
          ];
          deps = _: { };
        });
        # The alias with the dependency wired explicitly builds.
        aliasWithDep =
          let
            c = clusterWith {
              aliases = [
                "storageClasses"
                "mayastor"
              ];
            };
          in
          builds c && etcdClass c == "local-path";
        # With the alias and no dependency wired, a named class builds.
        aliasWithNamedClass =
          let
            c = clusterWith {
              aliases = [
                "storageClasses"
                "mayastor"
              ];
              deps = _: { };
              config.etcd.storage.storageClassName = "local";
            };
          in
          builds c && etcdClass c == "local";
        # With the alias and only an import answering storageClasses, the
        # dependency stays unbound: the managed instance shadows the import
        # of its own name, so etcd has no class.
        aliasWithShadowedImport = evalFails (clusterWith {
          aliases = [
            "storageClasses"
            "mayastor"
          ];
          deps = _: { };
          extra.instances.mayastor.local-path.aliases = [ "storageClasses" ];
        });
        selfRef = evalFails (clusterWith {
          deps = ref: { storageClasses = ref.mayastor.mayastor; };
        });
        # A named class wins over the dependency, unless it is one of this
        # instance's classes.
        namedClass =
          let
            c = clusterWith { config.etcd.storage.storageClassName = "local"; };
          in
          builds c && etcdClass c == "local";
        namedOwnClass = evalFails (clusterWith {
          config = {
            storageClasses.ms-2.parameters.repl = "2";
            etcd.storage.storageClassName = "ms-2";
          };
        });
        namedOtherClass = builds (clusterWith {
          config = {
            storageClasses.ms-2.parameters.repl = "2";
            etcd.storage.storageClassName = "local";
          };
        });
        # The dependency gives one of this instance's class names.
        depOwnClass = evalFails (clusterWith {
          importClass = "ms-2";
          config.storageClasses.ms-2.parameters.repl = "2";
        });
        # Nothing provides storageClasses and no class is named.
        noProvider = evalFails (clusterWith {
          deps = _: { };
        });
      };
    in
    builtins.all (v: v) (builtins.attrValues cases)
    || throw "etcd class checks (true is the expected result for each): ${builtins.toJSON cases}";

  # A DiskPool is ready while its pool_status is Online, whatever its
  # PoolReady condition says, and the deploy does not wait for an
  # observedGeneration the DiskPool status never carries.
  mayastor-diskpool-readiness =
    let
      c = clusterWith {
        extra.cluster.nodes.node1.labels."openebs.io/engine" = "mayastor";
        config.diskPools.pool-1 = pool "node1" "/dev/sdb";
      };
      rule =
        builtins.fromJSON
          (byName "pool-1" (ofKind "DiskPool" (ms c))).metadata.annotations.${kixKeys.readiness};
    in
    rule == {
      path = "/status/pool_status";
      equals = "Online";
      observedGeneration = false;
    }
    || throw "DiskPool readiness: ${builtins.toJSON rule}";

  # Pools are checked against cluster.nodes while the cluster lists its
  # nodes and does not autoscale them.
  mayastor-pool-node-checks =
    let
      withNodes = autoscale: poolNode: {
        extra = {
          cluster.nodes.node1.labels."openebs.io/engine" = "mayastor";
          cluster.capabilities.nodeAutoscaling = autoscale;
        };
        config.diskPools.pool-1 = pool poolNode "/dev/sdb";
      };
      cases = {
        knownNode = builds (clusterWith (withNodes false "node1"));
        unknownNode = evalFails (clusterWith (withNodes false "node9"));
        unknownNodeAutoscaled = builds (clusterWith (withNodes true "node9"));
      };
    in
    builtins.all (v: v) (builtins.attrValues cases)
    || throw "pool node checks (true is the expected result for each): ${builtins.toJSON cases}";

  # A pool on a node whose labels in cluster.nodes lack io-engine's node
  # selector warns on the pool's node option.
  mayastor-unlabelled-pool-node-warns =
    let
      nodeWarnings =
        labels:
        builtins.filter (w: builtins.isAttrs w && (w.option or null) == "diskPools.pool-1.node") (
          mayastor.warnings {
            config = configOf { diskPools.pool-1 = pool "node1" "/dev/sdb"; };
            clusterConfig.cluster = {
              nodes.node1 = { inherit labels; };
              capabilities.nodeAutoscaling = false;
            };
          }
        );
    in
    (
      builtins.length (nodeWarnings { }) == 1 && nodeWarnings { "openebs.io/engine" = "mayastor"; } == [ ]
    )
    || throw "mayastor unlabelled pool node warning";

  # Flags and env variables the package derives are refused; the same
  # option with a flag or variable the package does not own builds.
  mayastor-owned-flags-and-env =
    let
      cases = {
        ioEngineGrpcEndpoint = evalFails (clusterWith {
          config.ioEngine.extraArgs = [ "--grpc-endpoint=0.0.0.0" ];
        });
        ioEngineShortGrpcEndpoint = evalFails (clusterWith {
          config.ioEngine.extraArgs = [ "-g=0.0.0.0" ];
        });
        ioEngineReactorMask = evalFails (clusterWith {
          config.ioEngine.extraArgs = [ "-m=0x3" ];
        });
        ioEngineOtherFlag = builds (clusterWith {
          config.ioEngine.extraArgs = [ "--log-format=json" ];
        });
        agentCoreStore = evalFails (clusterWith {
          config.agentCore.extraArgs = [ "--store=x:2379" ];
        });
        operatorEndpoint = evalFails (clusterWith {
          config.operatorDiskpool.extraArgs = [ "--endpoint=x" ];
        });
        etcdName = evalFails (clusterWith {
          config.etcd.env.ETCD_NAME = "x";
        });
        etcdQuota = evalFails (clusterWith {
          config.etcd.env.ETCD_QUOTA_BACKEND_BYTES = "1";
        });
        etcdLogLevel = builds (clusterWith {
          config.etcd.env.ETCD_LOG_LEVEL = "debug";
        });
        haNodeName = evalFails (clusterWith {
          config.agentHaNode.env.MY_NODE_NAME = "x";
        });
        haNodeRustLog = builds (clusterWith {
          config.agentHaNode.env.RUST_LOG = "debug";
        });
        poolSpecNode = evalFails (clusterWith {
          config.diskPools.pool-1 = pool "node1" "/dev/sdb" // {
            extraSpec.node = "node2";
          };
        });
        # A tunable flag in extraArgs replaces the package's default.
        tunableOnce =
          let
            args = containerArgs (deployment "api-rest" (clusterWith {
              config.apiRest.extraArgs = [ "--core-health-freq=10s" ];
            })) "api-rest";
          in
          builtins.filter (lib.hasPrefix "--core-health-freq") args == [ "--core-health-freq=10s" ];
      };
    in
    builtins.all (v: v) (builtins.attrValues cases)
    || throw "owned flags and env (true is the expected result for each): ${builtins.toJSON cases}";

  # Assertion messages for pools, snapshot classes, tolerations, and
  # io-engine's resources.
  mayastor-assertion-messages =
    let
      snapshotDep = {
        snapshotController = { };
      };
      cases = {
        valid =
          failedMessages {
            config = {
              diskPools.pool-1 = pool "node1" "/dev/sdb";
              volumeSnapshotClasses.snap = { };
              ioEngine.tolerations = [
                {
                  key = "storage";
                  operator = "Exists";
                  effect = "NoSchedule";
                }
              ];
            };
            deps = snapshotDep;
          } == [ ];
        sharedDisk =
          someMessageHas
            [ "diskPools name the same disk more than once" "/dev/sdb on node node1" "pool-a, pool-b" ]
            (failedMessages {
              config.diskPools = {
                pool-a = pool "node1" "/dev/sdb";
                pool-b = pool "node1" "/dev/sdb";
              };
            });
        sameDiskOtherNode =
          failedMessages {
            config.diskPools = {
              pool-a = pool "node1" "/dev/sdb";
              pool-b = pool "node2" "/dev/sdb";
            };
          } == [ ];
        reservedNames =
          let
            messages = failedMessages {
              config = {
                diskPools.root = pool "node1" "/dev/sdb";
                volumeSnapshotClasses.meta = { };
              };
              deps = snapshotDep;
            };
          in
          someMessageHas [ "diskPools.root: Kix reserves the keys \"root\" and \"meta\"" ] messages
          && someMessageHas [
            "config.volumeSnapshotClasses.meta: Kix reserves the keys \"root\" and \"meta\""
          ] messages;
        ownedResources =
          someMessageHas [ "ioEngine.resources sets cpu" "ioEngine.cpuCount" ]
            (failedMessages {
              config.ioEngine.resources.limits.cpu = "4";
            });
        twoDefaultSnapshotClasses =
          let
            default.annotations."snapshot.storage.kubernetes.io/is-default-class" = "true";
          in
          someMessageHas
            [
              "config.volumeSnapshotClasses.a and config.volumeSnapshotClasses.b each set"
              "Keep this annotation on at most one class"
            ]
            (failedMessages {
              config.volumeSnapshotClasses = {
                a = default;
                b = default;
              };
              deps = snapshotDep;
            });
        snapshotClassesWithoutApi =
          someMessageHas
            [
              "volumeSnapshotClasses defines snap"
              "no instance in the cluster provides a snapshot controller (the snapshotController role)"
            ]
            (failedMessages {
              config.volumeSnapshotClasses.snap = { };
            });
        tolerationWithoutKey =
          someMessageHas [ "ioEngine.tolerations[0] has a missing or empty key" "operator = \"Exists\"" ]
            (failedMessages {
              config.ioEngine.tolerations = [ { effect = "NoSchedule"; } ];
            });
        tolerationExistsWithValue =
          someMessageHas [ "csiNode.tolerations[1] sets value with operator \"Exists\"" ]
            (failedMessages {
              config.csiNode.tolerations = [
                { operator = "Exists"; }
                {
                  key = "k";
                  operator = "Exists";
                  value = "v";
                }
              ];
            });
        tolerationSecondsWithoutNoExecute =
          someMessageHas [ "ioEngine.tolerations[0] sets tolerationSeconds" "effect = \"NoExecute\"" ]
            (failedMessages {
              config.ioEngine.tolerations = [
                {
                  key = "k";
                  value = "v";
                  effect = "NoSchedule";
                  tolerationSeconds = 30;
                }
              ];
            });
      };
    in
    builtins.all (v: v) (builtins.attrValues cases)
    || throw "assertion messages (true is the expected result for each): ${builtins.toJSON cases}";

  # With the snapshot API, a VolumeSnapshotClass for the Mayastor driver and
  # the csi-snapshotter sidecar are rendered; without it, neither is.
  mayastor-snapshot-classes-with-snapshot-api =
    let
      withApi = clusterWith {
        extra = snapshotEnvironment;
        config.volumeSnapshotClasses.snap = { };
      };
      withoutApi = clusterWith { };
      vsc = byName "snap" (ofKind "VolumeSnapshotClass" (ms withApi));
      sidecars =
        cluster: map (c: c.name) (deployment "csi-controller" cluster).spec.template.spec.containers;
    in
    (
      vsc != null
      && vsc.driver == "io.openebs.csi-mayastor"
      && vsc.deletionPolicy == "Delete"
      && builtins.elem "csi-snapshotter" (sidecars withApi)
      && !(builtins.elem "csi-snapshotter" (sidecars withoutApi))
    )
    || throw "snapshot classes: VolumeSnapshotClass ${builtins.toJSON vsc}, sidecars ${builtins.toJSON (sidecars withApi)}";
  # At availability `zone`, a class with two or more replicas spreads them
  # by the cluster's zone label unless it sets a topology parameter itself,
  # and the node-labels Job copies each spread key to Mayastor's nodes.
  mayastor-zone-spread-classes =
    let
      c = clusterWith {
        extra = multiZone;
        config = {
          diskPools = {
            pool-1 = pool "node1" "/dev/sdb";
            pool-2 = pool "node2" "/dev/sdb";
          };
          storageClasses = {
            ms-2.parameters.repl = "2";
            ms-1.parameters.repl = "1";
            ms-off.parameters = {
              repl = "2";
              nodeSpreadTopologyKey = null;
            };
            ms-rack.parameters = {
              repl = "2";
              nodeSpreadTopologyKey = "example.com/rack";
            };
            ms-pool.parameters = {
              repl = "2";
              poolHasTopologyKey = "example.com/tier";
            };
          };
        };
      };
      params = name: (byName name (ofKind "StorageClass" (ms c))).parameters;
      job = byName "mayastor-node-labels" (ofKind "Job" (ms c));
      envOf =
        n: (lib.findFirst (e: e.name == n) { } (builtins.head job.spec.template.spec.containers).env).value;
      role = byName "mayastor-node-labels" (ofKind "ClusterRole" (ms c));
      jobHash = builtins.unsafeDiscardStringContext c.instances.mayastor.mayastor.raw.nodeLabels.out.identityHash;
      waitsForJob =
        name:
        lib.hasInfix jobHash (
          (byName name (ofKind "StorageClass" (ms c))).metadata.annotations.${kixKeys.dependsOn} or ""
        );
      cases = {
        zoneByDefault = (params "ms-2").nodeSpreadTopologyKey or null == "topology.kubernetes.io/zone";
        oneReplicaUnspread = !((params "ms-1") ? nodeSpreadTopologyKey);
        nullLeftOut = !((params "ms-off") ? nodeSpreadTopologyKey);
        ownKey = (params "ms-rack").nodeSpreadTopologyKey or null == "example.com/rack";
        otherTopologyParameter =
          !((params "ms-pool") ? nodeSpreadTopologyKey)
          && (params "ms-pool").poolHasTopologyKey == "example.com/tier";
        jobKeys =
          lib.sort lib.lessThan (lib.splitString " " (envOf "LABEL_KEYS")) == [
            "example.com/rack"
            "topology.kubernetes.io/zone"
          ];
        jobNodes = envOf "NODES" == "node1 node2";
        jobDialsApiRest = envOf "REST_URL" == "http://mayastor-api-rest.mayastor.svc.cluster.local:8081";
        roleReadsPoolNodes =
          role.rules == [
            {
              apiGroups = [ "" ];
              resources = [ "nodes" ];
              resourceNames = [
                "node1"
                "node2"
              ];
              verbs = [ "get" ];
            }
          ];
        classesWaitForJob = waitsForJob "ms-2" && waitsForJob "ms-1";
      };
    in
    builtins.all (v: v) (builtins.attrValues cases)
    || throw "zone spread (true is the expected result for each): ${builtins.toJSON cases}";

  # `cluster.topology.zoneKey` names the label the classes spread by.
  mayastor-zone-spread-custom-zone-key =
    let
      c = clusterWith {
        extra = lib.recursiveUpdate multiZone {
          cluster.topology.zoneKey = "example.com/zone";
        };
        config = {
          diskPools.pool-1 = pool "node1" "/dev/sdb";
          storageClasses.ms-2.parameters.repl = "2";
        };
      };
      key = (byName "ms-2" (ofKind "StorageClass" (ms c))).parameters.nodeSpreadTopologyKey or null;
    in
    key == "example.com/zone" || throw "spread key with a custom zoneKey: ${builtins.toJSON key}";

  # Below `zone`, classes keep their parameters and no Job is rendered:
  # Mayastor already puts each replica on a different node.
  mayastor-node-level-no-spread =
    let
      c = clusterWith {
        config = {
          diskPools.pool-1 = pool "node1" "/dev/sdb";
          storageClasses.ms-2.parameters.repl = "2";
        };
      };
      params = (byName "ms-2" (ofKind "StorageClass" (ms c))).parameters;
      jobs = ofKind "Job" (ms c);
    in
    (
      params == {
        repl = "2";
        protocol = "nvmf";
      }
      && jobs == [ ]
    )
    || throw "node level: parameters ${builtins.toJSON params}, ${toString (builtins.length jobs)} Job(s)";

  # A zone-spread class with more replicas than the cluster has zones is
  # refused, because Mayastor would refuse every volume of it. Lowering
  # the replicas or turning the spread off builds. The built clusters have
  # three zones, because the three etcd members need one zone each at
  # availability `zone`.
  mayastor-zone-spread-too-few-zones =
    let
      threeZones = {
        cluster.capabilities.multiNode = true;
        cluster.capabilities.availabilityZones = [
          "a"
          "b"
          "c"
        ];
      };
      withClass = parameters: {
        extra = threeZones;
        config.storageClasses.ms.parameters = parameters;
      };
      zoneConfig = {
        cluster = {
          topology.zoneKey = "topology.kubernetes.io/zone";
          capabilities.availabilityZones = [
            "a"
            "b"
          ];
        };
      };
      messages = map (a: "[${a.id or ""}] ${a.message}") (
        builtins.filter (a: !a.assertion) (
          (mayastorAt "zone").assertions {
            config = configOf { storageClasses.ms.parameters.repl = "3"; };
            deps = { };
            clusterConfig = zoneConfig;
          }
        )
      );
      cases = {
        refused = evalFails (
          clusterWith (withClass {
            repl = "4";
          })
        );
        fewerReplicas = builds (
          clusterWith (withClass {
            repl = "3";
          })
        );
        spreadOff = builds (
          clusterWith (withClass {
            repl = "4";
            nodeSpreadTopologyKey = null;
          })
        );
        message = someMessageHas [
          "[K6957]"
          "StorageClass \"ms\" (storageClasses.ms) requires 3 replicas across separate zones"
          "lists 2 zone(s)"
        ] messages;
      };
    in
    builtins.all (v: v) (builtins.attrValues cases)
    || throw "too few zones (true is the expected result for each): ${builtins.toJSON cases}";

  # The pool nodes' zone labels in cluster.nodes show fewer zones than a
  # zone-spread class has replicas.
  mayastor-too-few-pool-zones-warns =
    let
      zoneWarnings =
        zoneOfNode2:
        builtins.filter (w: builtins.isAttrs w && (w.rule or null) == "tooFewPoolZones") (
          (mayastorAt "zone").warnings {
            config = configOf {
              diskPools = {
                pool-1 = pool "node1" "/dev/sdb";
                pool-2 = pool "node2" "/dev/sdb";
              };
              storageClasses.ms-2.parameters.repl = "2";
            };
            clusterConfig.cluster = {
              topology.zoneKey = "topology.kubernetes.io/zone";
              nodes = {
                node1.labels."topology.kubernetes.io/zone" = "a";
                node2.labels."topology.kubernetes.io/zone" = zoneOfNode2;
              };
              capabilities.nodeAutoscaling = false;
            };
          }
        );
    in
    (builtins.length (zoneWarnings "a") == 1 && zoneWarnings "b" == [ ])
    || throw "too few pool zones warning: ${builtins.toJSON (zoneWarnings "a")}";
}
