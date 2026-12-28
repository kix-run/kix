# Tests for rook-ceph-operator, ceph-cluster, ceph-block-pool,
# ceph-filesystem, ceph-object-store, and ceph-object-bucket: the disks a
# cluster may take, where monitors, managers, and copies go at each
# availability level, what an instance may not set, the StorageClass
# parameters, the bucket's user, key, Job, and contract, the dashboard
# password, the policies on both ends of each connection, the alerts, and
# what each custom resource counts against a quota. Each refusal is beside a
# case that passes.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  dataVersionsOf,
  evalFails,
  alertRulesOf,
  allSelect,
  prometheusStub,
  netpolOn,
  multiZone,
  kixKeys,
  ...
}:

let
  approvals = import ../../../../clusters/approvals.nix;
  quotaUse = import ../../eval/quota.nix { inherit lib; };

  packages = lib.genAttrs [
    "rook-ceph-operator"
    "ceph-cluster"
    "ceph-block-pool"
    "ceph-filesystem"
    "ceph-object-store"
    "ceph-object-bucket"
    "snapshot-controller"
  ] (name: import (../../../packages/experimental + "/${name}"));
  secretPackage = import ../../../packages/stable/secret;
  secretRefPackage = import ../../../packages/stable/secret-ref;

  # ---------------------------------------------------- assertions by text

  zoneNodes = lib.listToAttrs (
    map
      (zone: lib.nameValuePair "node-${zone}" { labels."topology.kubernetes.io/zone" = "zone-${zone}"; })
      [
        "a"
        "b"
        "c"
      ]
  );

  # The `cluster` options the packages read, with `nodes` and `zones`.
  clusterConfigOf =
    {
      nodes ? { },
      zones ? null,
      nodeAutoscaling ? null,
      provider ? null,
    }:
    {
      cluster = {
        inherit nodes provider;
        capabilities = {
          availabilityZones = zones;
          inherit nodeAutoscaling;
        };
        topology = {
          zoneKey = "topology.kubernetes.io/zone";
          hostKey = "kubernetes.io/hostname";
        };
      };
    };

  # Return what `field` (`assertions` or `warnings`) of `package` finds in
  # `config` at `availability`.
  foundBy =
    field:
    {
      package,
      availability ? "node",
      config ? { },
      instanceName ? "ceph",
      deps ? { },
      cluster ? { },
    }:
    let
      attrs = package (
        lib.intersectAttrs (lib.functionArgs package) {
          scope = {
            inherit instanceName;
            namespaceName = "ceph";
          };
          inherit lib availability;
          kix = kixlib;
        }
      );
    in
    attrs.${field} {
      config = eval.evaluateInstanceConfig {
        packageOptions = attrs.options;
        instCfg.config.imports = [ config ];
        namespaceName = "ceph";
        inherit instanceName;
      };
      inherit deps;
      clusterConfig = clusterConfigOf cluster;
    };
  failed = args: map (a: a.message) (builtins.filter (a: !a.assertion) (foundBy "assertions" args));

  # True when `args` fail exactly one assertion and its message holds every
  # fragment.
  refuses =
    fragments: args:
    let
      messages = failed args;
    in
    builtins.length messages == 1
    && builtins.all (f: lib.hasInfix f (builtins.head messages)) fragments;
  passes = args: failed args == [ ];

  # Fail with the names of the false entries of `cases`.
  allTrue =
    what: cases:
    let
      wrong = builtins.attrNames (lib.filterAttrs (_: v: !v) cases);
    in
    wrong == [ ] || throw "${what}: ${builtins.toJSON wrong}";

  disk = "/dev/disk/by-id/nvme-disk";
  disksOn = nodes: {
    storage.nodes = lib.genAttrs nodes (_: {
      devices = [ disk ];
    });
  };
  three = disksOn [
    "node-a"
    "node-b"
    "node-c"
  ];
  volumes = {
    count = 3;
    size = "10Gi";
    storageClass = "cloud";
  };
  storage =
    config: args:
    {
      package = packages.ceph-cluster;
      config = {
        release = "20.2";
      }
      // config;
    }
    // args;

  # ------------------------------------------------------------- clusters

  levels = {
    none.cluster.availability.default = "none";
    node = {
      cluster.availability.default = "node";
      cluster.capabilities = {
        multiNode = true;
        availabilityZones = [ ];
      };
    };
    zone = lib.recursiveUpdate multiZone {
      cluster.availability.default = "zone";
      cluster.nodes = lib.mapAttrs' (
        n: v:
        lib.nameValuePair n {
          labels."topology.kubernetes.io/zone" =
            lib.removePrefix "zone-"
              v.labels."topology.kubernetes.io/zone";
        }
      ) zoneNodes;
    };
  };

  # The operator in `rook-ceph`, and in each of `namespaces` a ceph-cluster
  # `ceph` with `config` on the disks of three nodes, beside `others`.
  # `cephName` and `operatorName` rename the two instances.
  rook =
    {
      level ? "node",
      cephName ? "ceph",
      operatorName ? "rook-ceph-operator",
      namespaces ? [ "ceph" ],
      operator ? { },
      config ? { },
      ceph ? { },
      others ? { },
      modules ? [ ],
    }:
    mkCluster (
      [
        levels.${level}
        (approvals.rook-ceph-operator {
          namespace = "rook-ceph";
          name = operatorName;
          rbd = operator.config.csi.rbd.enabled or true;
        })
        {
          instances.rook-ceph.${operatorName} = lib.recursiveUpdate {
            package = packages.rook-ceph-operator;
          } operator;
        }
      ]
      ++ lib.concatMap (namespace: [
        (approvals.ceph-cluster {
          inherit namespace;
          name = cephName;
          encrypted = config.storage.encrypted or false;
        })
        {
          imports = map (name: approvals.ceph-daemons { inherit namespace name; }) (
            builtins.filter (name: others ? ${name}) [
              "shared"
              "objects"
            ]
          );
          instances.${namespace} = {
            ${cephName} = {
              package = packages.ceph-cluster;
              config = lib.recursiveUpdate (three // { release = "20.2"; }) config;
            }
            // ceph;
          }
          // others;
        }
      ]) namespaces
      ++ modules
    );

  inNs = ns: builtins.filter (m: (m.metadata.namespace or null) == ns);
  find =
    kind: name: all:
    byName name (ofKind kind all);
  cephClusterOf = all: (find "CephCluster" "ceph" all).spec;

  # A bucket `media` and its key in each of `namespaces`.
  bucketsIn =
    {
      namespaces ? [ "apps" ],
      config ? { },
      key ? {
        package = secretPackage;
        config = {
          source = ./rook-ceph.nix;
          keys = [
            "accessKeyId"
            "secretAccessKey"
          ];
        };
      },
    }:
    { ref, ... }:
    {
      instances = lib.genAttrs namespaces (ns: {
        media = {
          package = packages.ceph-object-bucket;
          deps.cephObjectStore = ref.ceph.objects;
          deps.accessKey = ref.${ns}.media-key;
          inherit config;
        };
        media-key = key;
      });
    };
  withStore = {
    objects.package = packages.ceph-object-store;
  };
in
{
  # Ceph takes over the disks it gets, so a cluster names them by paths that
  # still mean the same disk after a reboot, and Rook's patterns are off.
  rook-ceph-disks-are-named =
    let
      withDevice =
        device:
        storage (lib.recursiveUpdate three { storage.nodes.node-a.devices = lib.mkForce [ device ]; }) { };
      spec = cephClusterOf (manifests (rook { }));
    in
    allTrue "disk checks" {
      noStorage = refuses [ "names no disk" ] (storage { } { availability = "none"; });
      emptyNode = refuses [ "`storage.nodes.node-d`" "lists no devices" ] (
        storage (lib.recursiveUpdate three { storage.nodes.node-d = { }; }) { }
      );
      kernelName = refuses [ "\"/dev/sdb\"" "after a reboot" ] (withDevice "/dev/sdb");
      bareName = refuses [ "\"sdb\"" ] (withDevice "sdb");
      parentPath = refuses [ "by-id/../../sdb" ] (withDevice "/dev/disk/by-id/../../sdb");
      deviceMapper = refuses [ "/dev/mapper/vg-lv" ] (withDevice "/dev/mapper/vg-lv");
      # A file system UUID or label means that the disk holds data.
      byUuid = refuses [ "/dev/disk/by-uuid/1234" ] (withDevice "/dev/disk/by-uuid/1234");
      twice = refuses [ "the same path twice" ] (
        storage {
          storage.nodes = three.storage.nodes // {
            node-a.devices = [
              disk
              disk
            ];
          };
        } { }
      );
      unknownNode = refuses [ "\"node-c\"" "not in `cluster.nodes` (node-a, node-b, node-d)" ] (
        storage three {
          cluster.nodes = lib.genAttrs [ "node-a" "node-b" "node-d" ] (_: {
            labels = { };
          });
        }
      );
      badSetName = refuses [ "\"Data_1\"" ] (storage { storage.volumeSets.Data_1 = volumes; } { });
      byId = passes (withDevice disk);
      byPath = passes (withDevice "/dev/disk/by-path/pci-0000:00:1f.2-ata-1");
      byPartLabel = passes (withDevice "/dev/disk/by-partlabel/ceph-1");
      withClass = passes (withDevice {
        path = "/dev/disk/by-partuuid/1234";
        deviceClass = "nvme";
      });
      volumeSet = passes (storage { storage.volumeSets.data = volumes; } { });
      # An autoscaler adds nodes that the definition cannot list.
      autoscaled = passes (
        storage three {
          cluster = {
            nodes.pool.labels = { };
            nodeAutoscaling = true;
          };
        }
      );
      rendered =
        !spec.storage.useAllNodes
        && !spec.storage.useAllDevices
        &&
          map (n: n.name) spec.storage.nodes == [
            "node-a"
            "node-b"
            "node-c"
          ]
        && builtins.all (n: n.devices == [ { name = disk; } ]) spec.storage.nodes
        && !(spec ? cleanupPolicy);
    };

  # `extraSpec` reaches the CephCluster, and may not select disks, erase
  # them, skip Ceph's safety checks, or set what an option sets.
  rook-ceph-extra-spec =
    let
      with' = extraSpec: rook { config = { inherit extraSpec; }; };
      refused = extraSpec: evalFails (with' extraSpec);
    in
    allTrue "extraSpec" {
      allDevices = refused { storage.useAllDevices = true; };
      allNodes = refused { storage.useAllNodes = true; };
      deviceFilter = refused { storage.deviceFilter = "^sd."; };
      cleanup = refused { cleanupPolicy.confirmation = "yes-really-destroy-data"; };
      skipChecks = refused { skipUpgradeChecks = true; };
      continueUnhealthy = refused { continueUpgradeAfterChecksEvenIfNotHealthy = true; };
      hostNetwork = refused { network.provider = "host"; };
      monitors = refused { mon.count = 1; };
      poolSize = refused { cephConfig.global.osd_pool_default_size = "1"; };
      # The network policy of the version Jobs selects this label.
      jobLabel = refused { labels.all."app.kubernetes.io/component" = "x"; };
      free =
        (cephClusterOf (
          manifests (with' {
            crashCollector.daysToRetain = 30;
          })
        )).crashCollector == {
          daysToRetain = 30;
          disable = false;
        };
    };

  # At "node", `extraSpec` may add a node affinity and may not replace the
  # spread that keeps replicas on separate nodes. At "none" there is none.
  rook-ceph-extra-spec-keeps-spread =
    let
      anywhere.topologySpreadConstraints = [ ];
      onLabelled.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
        {
          matchExpressions = [
            {
              key = "storage";
              operator = "Exists";
            }
          ];
        }
      ];
      at =
        level: placement:
        rook {
          inherit level;
          config.extraSpec.placement.mgr = placement;
          others = {
            shared = {
              package = packages.ceph-filesystem;
              config.extraSpec.metadataServer.placement = placement;
            };
            objects = {
              package = packages.ceph-object-store;
              config.extraSpec.gateway.placement = placement;
            };
          };
        };
      only =
        kind: placement:
        rook {
          config = lib.optionalAttrs (kind == "ceph") { extraSpec.placement.mgr = placement; };
          others = {
            shared = {
              package = packages.ceph-filesystem;
              config.extraSpec = lib.optionalAttrs (kind == "shared") {
                metadataServer.placement = placement;
              };
            };
            objects = {
              package = packages.ceph-object-store;
              config.extraSpec = lib.optionalAttrs (kind == "objects") { gateway.placement = placement; };
            };
          };
        };
    in
    allTrue "placement in extraSpec" {
      managers = evalFails (only "ceph" anywhere);
      metadataServers = evalFails (only "shared" anywhere);
      gateways = evalFails (only "objects" anywhere);
      affinity = !(evalFails (at "node" onLabelled));
      none = !(evalFails (at "none" anywhere));
    };

  # Monitors keep a majority, managers have a standby, and the copies have
  # enough separate places at each level.
  rook-ceph-availability-refusals =
    let
      zones = [
        "zone-a"
        "zone-b"
        "zone-c"
      ];
      atZone = cluster: {
        availability = "zone";
        inherit cluster;
      };
      threeDisksOneNode.storage.nodes.node-a.devices = [
        "${disk}-1"
        "${disk}-2"
        "${disk}-3"
      ];
    in
    allTrue "availability checks" {
      twoNodes = refuses [ "on 2 nodes" "`copies` is 3" ] (
        storage (disksOn [
          "node-a"
          "node-b"
        ]) { }
      );
      threeNodes = passes (storage three { });
      oneNodeAtNode = refuses [ "on 1 nodes" ] (storage threeDisksOneNode { });
      oneNodeAtPod = passes (storage threeDisksOneNode { availability = "pod"; });
      twoDisksAtPod = refuses [ "on 2 disks or volumes" ] (
        storage (disksOn [
          "node-a"
          "node-b"
        ]) { availability = "pod"; }
      );
      # A single copy is always something the user wrote, also after a change
      # from three nodes to one.
      oneDiskAtNone = refuses [ "on 1 disks or volumes" "`copies` is 3" ] (
        storage (disksOn [ "node-a" ]) { availability = "none"; }
      );
      oneCopyAtNone = passes (
        storage (disksOn [ "node-a" ] // { copies = 1; }) { availability = "none"; }
      );
      oneCopyAtNode = refuses [ "`copies` is 1" ] (storage (three // { copies = 1; }) { });
      fourCopies = refuses [ "`copies` is 4" ] (storage (three // { copies = 4; }) { });
      twoVolumes = refuses [ "on 2 nodes" ] (
        storage {
          storage.volumeSets.data = volumes // {
            count = 2;
          };
        } { }
      );
      portableAtNode = refuses [ "`storage.volumeSets.data.portable`" "its own host" ] (
        storage {
          storage.volumeSets.data = volumes // {
            portable = true;
          };
        } { }
      );
      portableAtZone = passes (
        storage
          {
            storage.volumeSets.data = volumes // {
              portable = true;
            };
          }
          (atZone {
            inherit zones;
          })
      );
      evenMonitors = refuses [ "`monitors.count` is 4" "odd" ] (
        storage (three // { monitors.count = 4; }) { }
      );
      oneMonitor = refuses [ "`monitors.count` is 1" ] (storage (three // { monitors.count = 1; }) { });
      oneManager = refuses [ "`managers.count` is 1" ] (storage (three // { managers.count = 1; }) { });
      fiveMonitorsOnThreeNodes = refuses [ "`monitors.count` asks for 5 monitors" "has 3 nodes" ] (
        storage (three // { monitors.count = 5; }) { cluster.nodes = zoneNodes; }
      );
      fiveMonitorsNodesUnknown = passes (storage (three // { monitors.count = 5; }) { });
      twoZones = refuses [ "lists 2 zones" ] (
        storage { storage.volumeSets.data = volumes; } (atZone {
          zones = lib.take 2 zones;
        })
      );
      oneZoneOfDisks = refuses [ "on 1 zones" ] (
        storage three (atZone {
          inherit zones;
          nodes = lib.mapAttrs (_: _: { labels."topology.kubernetes.io/zone" = "zone-a"; }) zoneNodes;
        })
      );
      threeZones = passes (
        storage three (atZone {
          inherit zones;
          nodes = zoneNodes;
        })
      );
      # Kix cannot count the zones of nodes it does not know.
      unknownZones = passes (
        storage three (atZone {
          inherit zones;
        })
      );
    };

  # The Ceph version, the monitors' directory, and the Rook release.
  rook-ceph-other-refusals =
    let
      ceph = config: storage (three // config) { };
      passesAtAll = args: (builtins.tryEval (passes args)).value;
      operator = config: {
        package = packages.rook-ceph-operator;
        inherit config;
      };
      gke = config: foundBy "warnings" (operator config // { cluster.provider = "gke"; });
    in
    allTrue "other checks" {
      corruptingRelease = refuses [ "v20.2.0 can corrupt data" ] (ceph {
        images."20.2".tag = "v20.2.0";
      });
      nextPatch = passes (ceph {
        images."20.2".tag = "v20.2.1-20260301";
      });
      otherSeries = refuses [ "\"v19.2.8\"" "`release` is \"20.2\"" ] (ceph {
        images."20.2".tag = "v19.2.8";
      });
      unreadableTag = refuses [ "\"latest\"" "such as \"v20.2.6\"" ] (ceph {
        images."20.2".tag = "latest";
      });
      # Every series has a tested version, and nothing else is a series.
      everySeries =
        builtins.all
          (
            release:
            passes (ceph {
              inherit release;
            })
          )
          [
            "19.2"
            "20.2"
            "21.2"
          ];
      unsupportedCeph =
        !passesAtAll (ceph {
          release = "18.2";
        });
      patchAsRelease =
        !passesAtAll (ceph {
          release = "20.2.6";
        });
      shortDir = refuses [ "\"/var/lib\"" ] (ceph {
        dataDirHostPath = "/var/lib";
      });
      upDir = refuses [ "three levels deep" ] (ceph {
        dataDirHostPath = "/var/lib/rook/../kubelet";
      });
      noRelease = evalFails (rook {
        config.release = lib.mkForce (lib.mkIf false "20.2");
      });
      ownDir = passes (ceph {
        dataDirHostPath = "/data/rook/ceph";
      });
      operatorRelease = refuses [ "v1.20.1" ] (operator {
        image.tag = "v1.20.1";
      });
      operatorPatch = passes (operator {
        image.tag = "v1.21.6";
      });
      csiOperatorRelease = refuses [ "v1.2.0" ] (operator {
        csiOperator.image.tag = "v1.2.0";
      });
      ownedSetting = refuses [ "`settings.ROOK_CEPH_ALLOW_LOOP_DEVICES`" ] (operator {
        settings.ROOK_CEPH_ALLOW_LOOP_DEVICES = "true";
      });
      objectBucketClaims = refuses [ "ceph-object-bucket" ] (operator {
        settings.ROOK_OBC_WATCH_OPERATOR_NAMESPACE = "true";
      });
      freeSetting = passes (operator {
        settings.ROOK_LOG_LEVEL = "DEBUG";
      });
      unnamedVolume = refuses [ "`csi.nodePlugin.volumes`" ] (operator {
        csi.nodePlugin.volumes = [
          {
            volume = {
              name = "a";
              hostPath.path = "/nix";
            };
            mount = {
              name = "b";
              mountPath = "/nix";
            };
          }
        ];
      });
      gkeWarns = map (w: w.rule) (gke { }) == [ "gkeNodeImage" ];
      gkeSharedOnly = gke { csi.rbd.enabled = false; } == [ ];
      onlyOneOperator = evalFails (rook {
        modules = [
          { instances.second.rook-ceph-operator.package = packages.rook-ceph-operator; }
        ];
      });
    };

  # Pools, gateways, and metadata servers that the cluster cannot place, and
  # settings that would keep fewer copies.
  rook-ceph-pool-refusals =
    let
      pool = config: args: { package = packages.ceph-block-pool; } // { inherit config; } // args;
      filesystem = config: args: { package = packages.ceph-filesystem; } // { inherit config; } // args;
      store = config: args: { package = packages.ceph-object-store; } // { inherit config; } // args;
      threeNodes.cluster.nodes = zoneNodes;
      withPool =
        args: block:
        rook (
          args
          // {
            others = {
              block = {
                package = packages.ceph-block-pool;
              }
              // block;
            };
          }
        );
    in
    allTrue "pool checks" {
      twoCopies = refuses [ "`copies` is 2" ] (pool { copies = 2; } { });
      twoCopiesAtNone = passes (pool { copies = 2; } { availability = "none"; });
      # Lowering only the level of a pool removes no copies.
      clusterCopies =
        (find "CephBlockPool" "block" (manifests (withPool { } { availability = "none"; })))
        .spec.replicated.size == 3;
      size = refuses [ "`poolParameters` sets `min_size`" ] (pool { poolParameters.min_size = "1"; } { });
      freeParameter = passes (pool { poolParameters.compression_mode = "aggressive"; } { });
      snapshotsWithoutController = !passes (pool { volumeSnapshotClasses.block = { }; } { });
      fourMetadataServers = refuses [ "`metadataServers.active` asks for 4" "has 3 nodes" ] (
        filesystem { metadataServers.active = 2; } threeNodes
      );
      twoMetadataServers = passes (filesystem { } threeNodes);
      fourGateways = refuses [ "`gateways.count` asks for 4" ] (store { gateways.count = 4; } threeNodes);
      oneGateway = refuses [ "`gateways.count` is 1" ] (store { gateways.count = 1; } { });
      threeGateways = passes (store { gateways.count = 3; } threeNodes);
      longName = refuses [ "Rook allows 38" ] (
        store { } { instanceName = lib.fixedWidthString 39 "a" ""; }
      );
      longestName = passes (store { } { instanceName = lib.fixedWidthString 38 "a" ""; });

      # The next ones read the ceph-cluster dependency.
      tooManyCopies = evalFails (withPool { } { config.copies = 4; });
      enoughCopies = !evalFails (withPool { } { });
      levelAboveCluster = evalFails (withPool { ceph.availability = "none"; } { });
      levelOfCluster = !evalFails (withPool { ceph.availability = "none"; } { availability = "none"; });
      portableVolumes = evalFails (
        withPool {
          level = "zone";
          config.storage.volumeSets.data = volumes // {
            portable = true;
          };
        } { availability = "node"; }
      );
      otherNamespace = evalFails (rook {
        modules = [
          (
            { ref, ... }:
            {
              instances.apps.block = {
                package = packages.ceph-block-pool;
                deps.cephCluster = ref.ceph.ceph;
              };
            }
          )
        ];
      });
      driverOff = evalFails (withPool { operator.config.csi.rbd.enabled = false; } { });
      driverOffNoClass =
        !evalFails (
          withPool { operator.config.csi.rbd.enabled = false; } { config.storageClasses = lib.mkForce { }; }
        );
      ownedParameter = evalFails (
        withPool { } { config.storageClasses.block.parameters.pool = "other"; }
      );
      snapshotsOn =
        !evalFails (
          withPool {
            modules = [ { instances.snapshots.snapshot-controller.package = packages.snapshot-controller; } ];
          } { config.volumeSnapshotClasses.block = { }; }
        );
    };

  # Where the parts of a cluster go at each level.
  rook-ceph-placement =
    let
      others = {
        block.package = packages.ceph-block-pool;
        shared.package = packages.ceph-filesystem;
        objects.package = packages.ceph-object-store;
      };
      at =
        level:
        manifests (rook {
          inherit level others;
        });
      noneAll = at "none";
      nodeAll = at "node";
      zoneAll = at "zone";
      poolOf = all: (find "CephBlockPool" "block" all).spec;
      mgrPoolOf = all: (find "CephBlockPool" "builtin-mgr" all).spec;
      oneCopyAll = manifests (rook {
        level = "none";
        config.copies = 1;
        inherit others;
      });
      sizes =
        all:
        lib.unique (
          map (p: p.replicated) (
            [
              (poolOf all)
              (mgrPoolOf all)
              (filesystemOf all).metadataPool
              (storeOf all).dataPool
              (storeOf all).metadataPool
            ]
            ++ (filesystemOf all).dataPools
          )
        );
      threeCopies = [
        {
          size = 3;
          requireSafeReplicaSize = true;
        }
      ];
      filesystemOf = all: (find "CephFilesystem" "shared" all).spec;
      storeOf = all: (find "CephObjectStore" "objects" all).spec;
      failureDomains =
        all:
        lib.unique (
          map (p: p.failureDomain) (
            [
              (poolOf all)
              (mgrPoolOf all)
              (filesystemOf all).metadataPool
              (storeOf all).dataPool
              (storeOf all).metadataPool
            ]
            ++ (filesystemOf all).dataPools
          )
        );
      setsAll = manifests (rook {
        level = "zone";
        config.storage = {
          volumeSets.data = volumes;
          encrypted = true;
        };
      });
      set = builtins.head (cephClusterOf setsAll).storage.storageClassDeviceSets;
    in
    allTrue "placement" {
      none =
        (cephClusterOf noneAll).mon == {
          count = 1;
          allowMultiplePerNode = true;
        }
        && (cephClusterOf noneAll).mgr.count == 1
        && failureDomains noneAll == [ "osd" ]
        && sizes noneAll == threeCopies
        && !(filesystemOf noneAll).metadataServer.activeStandby
        && (storeOf noneAll).gateway.instances == 1;
      node =
        (cephClusterOf nodeAll).mon == {
          count = 3;
          allowMultiplePerNode = false;
        }
        &&
          (cephClusterOf nodeAll).mgr == {
            count = 2;
            allowMultiplePerNode = false;
          }
        && failureDomains nodeAll == [ "host" ]
        && sizes nodeAll == threeCopies
        && (poolOf nodeAll).enableCrushUpdates
        && (filesystemOf nodeAll).metadataServer.activeStandby
        && (storeOf nodeAll).gateway.instances == 2
        &&
          map (c: c.topologyKey) (storeOf nodeAll).gateway.placement.topologySpreadConstraints == [
            "kubernetes.io/hostname"
          ];
      zone =
        (cephClusterOf zoneAll).mon == {
          count = 3;
          allowMultiplePerNode = false;
          failureDomainLabel = "topology.kubernetes.io/zone";
          zones = map (name: { inherit name; }) [
            "a"
            "b"
            "c"
          ];
        }
        && failureDomains zoneAll == [ "zone" ]
        && builtins.elem "topology.kubernetes.io/zone" (
          map (c: c.topologyKey) (cephClusterOf zoneAll).placement.mgr.topologySpreadConstraints
        );
      # Every pool follows the cluster, and the warning about it is muted.
      oneCopy =
        sizes oneCopyAll == [
          {
            size = 1;
            requireSafeReplicaSize = false;
          }
        ]
        && (cephClusterOf oneCopyAll).cephConfig.global.osd_pool_default_size == "1"
        && (cephClusterOf oneCopyAll).healthCheck.muteHealthWarning.POOL_NO_REDUNDANCY.policy == "mute"
        && (cephClusterOf noneAll).healthCheck.muteHealthWarning.POOL_NO_REDUNDANCY.policy == "unmute";
      # Data is kept when a pool's resource is deleted by hand.
      kept = (filesystemOf nodeAll).preserveFilesystemOnDelete && (storeOf nodeAll).preservePoolsOnDelete;
      volumeSet =
        set.name == "data"
        && set.count == 3
        && !set.portable
        && set.encrypted
        && (builtins.head set.volumeClaimTemplates).spec.volumeMode == "Block"
        && (builtins.head set.volumeClaimTemplates).metadata.name == "data"
        && (builtins.head set.preparePlacement.topologySpreadConstraints).minDomains == 3
        && (cephClusterOf setsAll).storage.config.encryptedDevice == "true";
    };

  # A tolerated taint reaches the metadata servers and gateways, which do
  # not read the CephCluster's placement.
  rook-ceph-tolerations =
    let
      tolerations = [
        {
          key = "storage";
          operator = "Exists";
        }
      ];
      all = manifests (rook {
        config = { inherit tolerations; };
        others = {
          shared.package = packages.ceph-filesystem;
          objects.package = packages.ceph-object-store;
        };
      });
      keys = map (t: t.key);
    in
    allTrue "tolerations" {
      cluster = keys (cephClusterOf all).placement.all.tolerations == [ "storage" ];
      filesystem =
        keys (find "CephFilesystem" "shared" all).spec.metadataServer.placement.tolerations
        == [ "storage" ];
      store =
        keys (find "CephObjectStore" "objects" all).spec.gateway.placement.tolerations == [ "storage" ];
    };

  # Two Ceph clusters under one operator keep their directories, Secrets,
  # and classes apart, and their cluster-wide names differ.
  rook-ceph-two-clusters =
    let
      cluster = rook {
        namespaces = [
          "ceph"
          "ceph-archive"
        ];
        others = { };
        modules = [
          {
            instances.ceph.block.package = packages.ceph-block-pool;
            instances.ceph-archive.archive.package = packages.ceph-block-pool;
          }
        ];
      };
      all = manifests cluster;
      directories = map (c: c.spec.dataDirHostPath) (ofKind "CephCluster" all);
      class = name: (find "StorageClass" name all).parameters;
    in
    allTrue "two clusters" {
      builds = !evalFails cluster;
      directories =
        builtins.sort builtins.lessThan directories == [
          "/var/lib/rook/ceph"
          "/var/lib/rook/ceph-archive"
        ];
      secrets =
        (class "block")."csi.storage.k8s.io/node-stage-secret-namespace" == "ceph"
        && (class "archive")."csi.storage.k8s.io/node-stage-secret-namespace" == "ceph-archive"
        && (class "archive").clusterID == "ceph-archive";
    };

  # Ceph gives a pool marked `bulk` its full share of placement groups at
  # once, which passes the limit per disk on a small cluster, so the package
  # does not mark any. The user's pool settings reach only the pool with data.
  rook-ceph-pool-parameters =
    let
      specs =
        config:
        let
          all = manifests (rook {
            others = {
              shared = {
                package = packages.ceph-filesystem;
                inherit config;
              };
              objects = {
                package = packages.ceph-object-store;
                inherit config;
              };
            };
          });
        in
        {
          shared = (find "CephFilesystem" "shared" all).spec;
          objects = (find "CephObjectStore" "objects" all).spec;
        };
      plain = specs { };
      bulk = specs { poolParameters.bulk = "true"; };
      given.bulk = "true";
    in
    allTrue "pool parameters" {
      noneByDefault =
        !(plain.objects.dataPool ? parameters)
        && !(plain.objects.metadataPool ? parameters)
        && !(builtins.head plain.shared.dataPools ? parameters);
      objects = bulk.objects.dataPool.parameters == given && !(bulk.objects.metadataPool ? parameters);
      shared =
        (builtins.head bulk.shared.dataPools).parameters == given
        && !(bulk.shared.metadataPool ? parameters);
    };

  # Rook starts its pods with ServiceAccounts of fixed names in the
  # cluster's namespace, and does not create them. Without its account a
  # pod is never created.
  rook-ceph-service-accounts =
    let
      accounts = map (a: a.metadata.name) (
        inNs "ceph" (
          ofKind "ServiceAccount" (
            manifests (rook {
              others = withStore;
            })
          )
        )
      );
    in
    allTrue "ServiceAccounts" (
      lib.genAttrs [
        "rook-ceph-cmd-reporter"
        "rook-ceph-default"
        "rook-ceph-mgr"
        "rook-ceph-osd"
        "rook-ceph-rgw"
      ] (name: builtins.elem name accounts)
    );

  # Rook looks for its own container by name and exits when it is missing.
  # Without a probe, only minReadySeconds keeps Kix from counting a pod that
  # is about to exit as ready.
  rook-ceph-operator-starts =
    let
      spec = (find "Deployment" "rook-ceph-operator" (manifests (rook { }))).spec;
    in
    allTrue "operator Deployment" {
      container = map (c: c.name) spec.template.spec.containers == [ "rook-ceph-operator" ];
      waits = spec.minReadySeconds == 10;
    };

  # Rook holds the deletion of a pool while it has volumes. The Ceph cluster
  # and the CSI drivers must stay as long, so each pool, file system, and
  # object store depends on the cluster, and the cluster on the drivers. A
  # Driver names no controller, because Kix would then delete it in the
  # foreground, and the Ceph CSI operator makes its pods again meanwhile.
  rook-ceph-deletion-order =
    let
      cluster = rook {
        others = {
          block.package = packages.ceph-block-pool;
          shared.package = packages.ceph-filesystem;
          objects.package = packages.ceph-object-store;
        };
      };
      all = manifests cluster;
      hashOf = r: builtins.unsafeDiscardStringContext r.out.identityHash;
      operator = cluster.instances.rook-ceph.rook-ceph-operator.raw;
      needs =
        kind: name: lib.splitString "," (find kind name all).metadata.annotations.${kixKeys.dependsOn};
      after =
        kind: name: other:
        builtins.elem "requires:${other}" (needs kind name);
      cephCluster = hashOf cluster.instances.ceph.ceph.raw.cluster;
      drivers = builtins.attrValues operator.driverResources;
    in
    allTrue "deletion order" {
      pool = after "CephBlockPool" "block" cephCluster;
      filesystem = after "CephFilesystem" "shared" cephCluster;
      objectStore = after "CephObjectStore" "objects" cephCluster;
      drivers = builtins.all (d: after "CephCluster" "ceph" (hashOf d)) drivers;
      csiOperator = builtins.all (d: after "Driver" d.name (hashOf operator.csiOperator)) drivers;
      background = builtins.all (
        d: !(builtins.any (lib.hasPrefix "controller:") (needs "Driver" d.name))
      ) drivers;
    };

  # The StorageClasses name the drivers, the pool, and the Secrets Rook
  # makes, and take the driver's own settings.
  rook-ceph-storage-classes =
    let
      cluster = rook {
        others = {
          block = {
            package = packages.ceph-block-pool;
            config.storageClasses = {
              block.annotations."storageclass.kubernetes.io/is-default-class" = "true";
              block-xfs = {
                reclaimPolicy = "Retain";
                parameters."csi.storage.k8s.io/fstype" = "xfs";
              };
            };
          };
          shared.package = packages.ceph-filesystem;
        };
      };
      all = manifests cluster;
      class = name: find "StorageClass" name all;
    in
    allTrue "storage classes" {
      block =
        (class "block").provisioner == "rook-ceph.rbd.csi.ceph.com"
        && (class "block").parameters.pool == "block"
        && (class "block").parameters."csi.storage.k8s.io/fstype" == "ext4"
        && (class "block").allowVolumeExpansion;
      # A class of the user's own is added to the one with the instance's name.
      added =
        let
          both = manifests (rook {
            others.block = {
              package = packages.ceph-block-pool;
              config.storageClasses.block-retain.reclaimPolicy = "Retain";
            };
          });
        in
        map (c: c.metadata.name) (ofKind "StorageClass" both) == [
          "block"
          "block-retain"
        ];
      custom =
        (class "block-xfs").reclaimPolicy == "Retain"
        && (class "block-xfs").parameters."csi.storage.k8s.io/fstype" == "xfs"
        && (class "block-xfs").parameters.pool == "block";
      shared =
        (class "shared").provisioner == "rook-ceph.cephfs.csi.ceph.com"
        && (class "shared").parameters.fsName == "shared"
        && (class "shared").parameters.pool == "shared-replicated"
        &&
          (class "shared").parameters."csi.storage.k8s.io/provisioner-secret-name"
          == "rook-csi-cephfs-provisioner";
      out =
        cluster.instances.ceph.block.out.storageClassName == "block"
        && cluster.instances.ceph.shared.out.storageClassName == "shared";
      # Without a snapshot controller the sidecar that needs its definitions
      # does not run.
      snapshotsOff =
        (find "OperatorConfig" "ceph-csi-operator-config" all).spec.driverSpecDefaults.snapshotPolicy
        == "none";
    };

  # The dashboard takes its password from the user, in the Secret that Rook
  # reads.
  rook-ceph-dashboard =
    let
      withPassword =
        name:
        rook {
          config.dashboard.enabled = true;
          modules = [
            (
              { ref, ... }:
              {
                instances.ceph.ceph.deps.dashboardPassword = ref.ceph.${name};
                instances.ceph.${name} = {
                  package = secretPackage;
                  config.stringData.password = "test";
                };
              }
            )
          ];
        };
      good = withPassword "rook-ceph-dashboard-password";
    in
    allTrue "dashboard" {
      off = !(cephClusterOf (manifests (rook { }))).dashboard.enabled;
      withoutPassword = evalFails (rook {
        config.dashboard.enabled = true;
      });
      otherName = evalFails (withPassword "dashboard");
      on =
        (cephClusterOf (manifests good)).dashboard == {
          enabled = true;
          ssl = false;
          port = 7000;
        }
        && toString good.instances.ceph.ceph.out.dashboard.port == "7000";
    };

  # A bucket: a user with the given key in the object store's namespace, a
  # Job in the consumer's, and the s3Bucket contract. Buckets with one name
  # in two namespaces do not meet.
  rook-ceph-object-bucket =
    let
      cluster = rook {
        others = withStore;
        modules = [
          netpolOn
          (bucketsIn {
            namespaces = [
              "apps"
              "blog"
            ];
            config = {
              quota.maxSize = "5Gi";
              lifecycle.expireAfterDays = 7;
            };
          })
        ];
      };
      all = manifests cluster;
      user = (find "CephObjectStoreUser" "media-apps" all).spec;
      job = find "Job" "media-bucket" (inNs "apps" all);
      env = lib.listToAttrs (
        map (
          e: lib.nameValuePair e.name (e.value or e.valueFrom)
        ) (builtins.head job.spec.template.spec.containers).env
      );
      out = cluster.instances.apps.media.out;
      unsealed = rook {
        others = withStore;
        modules = [
          (bucketsIn {
            key = {
              package = secretRefPackage;
              config.keys = [
                "accessKeyId"
                "secretAccessKey"
              ];
            };
          })
        ];
      };
    in
    allTrue "object bucket" {
      users =
        map (u: u.metadata.name) (ofKind "CephObjectStoreUser" all) == [
          "media-apps"
          "media-blog"
        ];
      user =
        user.store == "objects"
        &&
          user.quotas == {
            maxBuckets = 1;
            maxSize = "5Gi";
          }
        &&
          (builtins.head user.keys).secretKeyRef == {
            name = "media-apps-access-key";
            key = "secretAccessKey";
          };
      keyCopy = find "Secret" "media-apps-access-key" (inNs "ceph" all) != null;
      # Another kind of secret: the site writes the copy itself.
      noKeyCopy =
        !evalFails unsealed
        && find "Secret" "media-apps-access-key" (inNs "ceph" (manifests unsealed)) == null;
      job =
        env.BUCKET == "apps-media"
        && env.S3_URL == "http://rook-ceph-rgw-objects.ceph.svc.cluster.local:80"
        && env.SECRET_ACCESS_KEY.secretKeyRef.key == "secretAccessKey"
        && (builtins.fromJSON env.LIFECYCLE).expireAfterDays == 7;
      contract =
        out.bucket == "apps-media"
        && out.region == "us-east-1"
        && out.pathStyle
        && out.expireAfterDays == 7
        && out.permissions.owner;
      badName = evalFails (rook {
        others = withStore;
        modules = [ (bucketsIn { config.bucket = "Media_Files"; }) ];
      });
    };

  # Both ends of every connection have a rule once an enforcer runs, and
  # nothing renders without one.
  rook-ceph-network-policy =
    let
      args = {
        others = {
          shared.package = packages.ceph-filesystem;
          objects.package = packages.ceph-object-store;
        };
      };
      quiet = manifests (rook args);
      all = manifests (rook (args // { modules = [ netpolOn ]; }));
      policies = ns: builtins.filter (m: lib.hasSuffix "NetworkPolicy" m.kind) (inNs ns all);
      names = ns: map (m: m.metadata.name) (policies ns);
      has = ns: builtins.all (n: builtins.elem n (names ns));
      rotation = manifests (rook {
        config.extraSpec.security.keyRotation.enabled = true;
        modules = [ netpolOn ];
      });
    in
    allTrue "network policy" {
      # Rook's version Jobs have a different `app` label for the cluster, the
      # file systems, and the object stores. The policy selects the label
      # that the CephCluster puts on all of them.
      versionJobs =
        (byName "ceph-cmd-reporter-api-server" (policies "ceph")).spec.endpointSelector.matchLabels
        == (cephClusterOf all).labels.cmdreporter;
      keyRotation =
        builtins.any (m: m.metadata.name == "ceph-osd-key-rotation-api-server") rotation
        && !(has "ceph" [ "ceph-osd-key-rotation-api-server" ]);
      ceph = has "ceph" [
        "ceph-ceph"
        "ceph-mon-from-nodes"
        "ceph-mgr-from-nodes"
        "ceph-osd-from-nodes"
        "ceph-mds-from-nodes"
        "ceph-mgr-api-server"
        "ceph-osd-api-server"
        "ceph-osd-prepare-api-server"
        "ceph-cmd-reporter-api-server"
        "objects-gateway-ingress"
      ];
      operator = has "rook-ceph" [
        "ceph-ceph-operator-egress"
        "ceph-objects-gateway-egress"
      ];
      # Without the dashboard the manager does not call the gateway.
      noDashboardRule = !(builtins.elem "objects-dashboard-egress" (names "ceph"));
      off = !(builtins.any (m: lib.hasSuffix "NetworkPolicy" m.kind) quiet);
    };

  # Ceph warns for as long as clients may use the older key type. The package
  # mutes those warnings with that type only, so that a new cluster is
  # healthy and its health alerts mean something.
  rook-ceph-key-type-warnings =
    let
      specWith =
        config:
        cephClusterOf (
          manifests (rook {
            inherit config;
          })
        );
      policies =
        spec:
        lib.unique (
          lib.mapAttrsToList (_: w: w.policy) (
            lib.filterAttrs (code: _: lib.hasPrefix "AUTH_" code) spec.healthCheck.muteHealthWarning
          )
        );
      older = specWith { };
      newer = specWith { extraSpec.security.cephx.csi.keyType = "aes256k"; };
    in
    allTrue "key type warnings" {
      older = older.security.cephx.csi.keyType == "aes" && policies older == [ "mute" ];
      newer = newer.security.cephx.csi.keyType == "aes256k" && policies newer == [ "unmute" ];
    };

  # Every alert reads the series of its own instance, the quorum alert
  # follows the monitor count and the alert on missing OSDs the disk count,
  # and none renders without Prometheus.
  rook-ceph-alerts =
    let
      withPrometheus =
        level:
        manifests (rook {
          inherit level;
          modules = [ { instances.monitoring.prometheus.package = prometheusStub; } ];
        });
      ruleOf = level: instance: alertRulesOf "PrometheusRule" instance (withPrometheus level);
      ceph = ruleOf "node" "ceph";
    in
    allTrue "alerts" {
      cluster = allSelect ''namespace="ceph",job="ceph/ceph-mgr"'' ceph;
      operator = allSelect ''namespace="rook-ceph",service="rook-ceph-operator-metrics"'' (
        ruleOf "node" "rook-ceph-operator"
      );
      quorum = lib.hasInfix "<= 2" ceph.CephMonitorQuorumAtRisk.expr;
      disks =
        lib.hasSuffix "< 3" ceph.CephOsdMissing.expr && lib.hasSuffix "> 3" ceph.CephOsdNotInStorage.expr;
      oneMonitor = !(ruleOf "none" "ceph" ? CephMonitorQuorumAtRisk);
      off = ofKind "PrometheusRule" (manifests (rook { })) == [ ];
    };

  # A renamed instance updates the same objects. Two CephClusters in one
  # namespace, or two Rook operators, would work against each other, and
  # Kubernetes refuses a new selector on a Deployment.
  rook-ceph-instance-names =
    let
      objects =
        names:
        let
          all = manifests (
            rook (
              names
              // {
                others = {
                  block.package = packages.ceph-block-pool;
                  shared.package = packages.ceph-filesystem;
                  objects.package = packages.ceph-object-store;
                };
                modules = [
                  netpolOn
                  { instances.monitoring.prometheus.package = prometheusStub; }
                ];
              }
            )
          );
          id = m: "${m.kind}/${m.metadata.namespace or ""}/${m.metadata.name}";
        in
        lib.listToAttrs (
          map
            (m: lib.nameValuePair (id m) (if m.kind == "ServiceMonitor" then null else m.spec.selector or null))
            (
              builtins.filter (
                m:
                m.kind != "PackageInstance"
                # Kix names the policies it writes itself after the instance, and
                # makes the new ones before it prunes the old ones.
                && !((m.metadata.namespace or null) == "rook-ceph" && m.kind == "CiliumNetworkPolicy")
              ) all
            )
        );
      before = objects { };
      after = objects {
        cephName = "storage";
        operatorName = "rook";
      };
      changed = builtins.filter (id: before.${id} or null != after.${id} or null || !(after ? ${id})) (
        builtins.attrNames before
      );
    in
    (changed == [ ] && builtins.attrNames before == builtins.attrNames after)
    || throw "renaming the instances changes ${
      builtins.toJSON {
        inherit changed;
        new = builtins.attrNames (removeAttrs after (builtins.attrNames before));
      }
    }";

  # What each kind counts against a ResourceQuota, and which kinds hold data.
  rook-ceph-custom-resources =
    let
      raw = (rook { }).instances.rook-ceph.rook-ceph-operator.raw;
      declaration = kind: (raw.crds.${kind}.out.cr { })._crd;
      use =
        kind: spec:
        quotaUse.useOf {
          manifest = {
            metadata.name = "x";
            inherit spec;
          };
          declared = (declaration kind).usesAtLeast;
        };
      requests.cpu = "1";
      cluster = use "cephClusters" {
        mon.count = 3;
        mgr.count = 2;
        resources =
          lib.genAttrs
            [
              "mon"
              "mgr"
              "osd"
            ]
            (_: {
              inherit requests;
            });
        storage = {
          nodes = [ { devices = [ { name = "a"; } ]; } ];
          storageClassDeviceSets = [
            {
              count = 3;
              volumeClaimTemplates = [ { spec.resources.requests.storage = "1Gi"; } ];
            }
          ];
        };
      };
      filesystem = use "cephFilesystems" {
        metadataServer = {
          activeCount = 2;
          activeStandby = true;
          resources = { inherit requests; };
        };
      };
      store = use "cephObjectStores" {
        gateway = {
          instances = 2;
          resources = { inherit requests; };
        };
      };
      all = manifests (rook {
        others = {
          block.package = packages.ceph-block-pool;
          shared.package = packages.ceph-filesystem;
          objects.package = packages.ceph-object-store;
        };
        modules = [ (bucketsIn { }) ];
      });
      cephKinds = builtins.filter (m: lib.hasPrefix "ceph.rook.io/" (m.apiVersion or "")) all;
    in
    allTrue "custom resources: ${builtins.toJSON { inherit cluster filesystem store; }}" {
      cluster =
        cluster.pods == 9
        && cluster."requests.cpu" == 9000
        && cluster.persistentvolumeclaims == 3
        && cluster."requests.storage" == 3 * 1024 * 1024 * 1024;
      filesystem = filesystem.pods == 4 && filesystem."requests.cpu" == 4000;
      store = store.pods == 2 && store.services == 1;
      holdData =
        cephKinds != [ ]
        && builtins.all (m: m.metadata.annotations.${kixKeys.holdsData} or "" == "true") cephKinds;
    };

  # crds/sources.txt and rbac/sources.txt name the releases the packages do.
  rook-ceph-sources-match-release =
    let
      attrsOf =
        package:
        package {
          scope = {
            instanceName = "x";
            namespaceName = "x";
          };
          inherit lib;
          kix = kixlib;
          availability = "none";
        };
      release = (attrsOf packages.rook-ceph-operator).meta.version;
      csiRelease = (attrsOf packages.rook-ceph-operator).options.csiOperator.image.tag.default;
      urls =
        file:
        builtins.filter (l: l != "" && !lib.hasPrefix "#" l) (
          map (l: builtins.head (lib.splitString " " (lib.trim l))) (
            lib.splitString "\n" (builtins.readFile file)
          )
        );
      folder = ../../../packages/experimental;
      sources = lib.concatMap urls [
        (folder + "/rook-ceph-operator/crds/sources.txt")
        (folder + "/rook-ceph-operator/rbac/sources.txt")
        (folder + "/ceph-cluster/rbac/sources.txt")
      ];
      stray = builtins.filter (
        u:
        !(
          lib.hasInfix "/rook/rook/${release}/" u || lib.hasInfix "/ceph/ceph-csi-operator/${csiRelease}/" u
        )
      ) sources;
    in
    (builtins.length sources >= 3 && stray == [ ])
    || throw "sources.txt URLs not at ${release} or ${csiRelease}: ${builtins.toJSON stray}";

  # The exporter and the crash collector of Ceph 21.2 need more memory.
  rook-ceph-helper-memory =
    let
      limits =
        release:
        let
          inherit
            (cephClusterOf (
              manifests (rook {
                config = { inherit release; };
              })
            ))
            resources
            ;
        in
        [
          resources.exporter.limits.memory
          resources.crashcollector.limits.memory
        ];
      got = lib.genAttrs [ "19.2" "20.2" "21.2" ] limits;
    in
    got == {
      "19.2" = [
        "128Mi"
        "60Mi"
      ];
      "20.2" = [
        "128Mi"
        "60Mi"
      ];
      "21.2" = [
        "512Mi"
        "512Mi"
      ];
    }
    || throw "rook-ceph-helper-memory: ${builtins.toJSON got}";

  # The CephCluster carries the whole Ceph version, because Ceph cannot go back
  # to an older point release either.
  rook-ceph-data-version =
    let
      got =
        map
          (
            release:
            dataVersionsOf (
              manifests (rook {
                config = { inherit release; };
              })
            )
          )
          [
            "19.2"
            "20.2"
          ];
    in
    got == [
      { "CephCluster/ceph" = "19.2.8"; }
      { "CephCluster/ceph" = "20.2.6"; }
    ]
    || throw "rook-ceph-data-version: ${builtins.toJSON got}";
}
