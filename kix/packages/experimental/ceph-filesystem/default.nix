# ceph-filesystem: a shared file system on a ceph-cluster (CephFilesystem)
# and the StorageClasses for ReadWriteMany volumes from it.
#
# Each volume is a directory with its own quota (a CephFS subvolume). Pods on
# any number of nodes can read and write it at the same time. For a database
# or another program that one pod runs, ceph-block-pool is faster.
#
# Minimal instance, in the namespace of the ceph-cluster:
#
#   instances.ceph.shared.package = packages.experimental.ceph-filesystem;
#
# It makes one StorageClass with the instance's name.
#
# Metadata servers (MDS): one active server by default, and above
# availability "none" a standby for each active one, on another node ("node")
# or in another zone ("zone"). While a standby takes over, reads and writes
# wait. Rook creates their PodDisruptionBudget.
#
# Before the first start, Rook runs a Job with the Ceph image and creates the
# pools. On a slow cluster that can pass the five minutes that `kix deploy`
# waits for the CephFilesystem, so pass `--timeout 30m` there.
#
# Copies: as in ceph-block-pool, for file data and metadata alike.
#
# Renaming the instance makes a new, empty file system and a new StorageClass.
# Existing volumes stay in the old one.
#
# What deleting destroys: a claim's volume, when the claim is deleted and its
# class has reclaimPolicy Delete (the default). When the instance is gone and
# a deploy runs with `--prune`, Kix deletes the CephFilesystem, and Rook
# holds the deletion while the file system has volumes. When Rook does delete
# it, only the metadata servers go: `preserveFilesystemOnDelete`, which this
# package always sets, keeps the file system and its pools in Ceph. A
# CephFilesystem with the same name uses it again. Until then Ceph reports
# HEALTH_ERR (MDS_ALL_DOWN). To remove it for good, run `ceph fs rm` and `ceph
# osd pool rm` as in the guide.
#
# Dependencies:
#   cephCluster                    in the same namespace.
#   snapshotController (optional)  for `volumeSnapshotClasses`.
#
# Privileges: the metadata server pods mount the ceph-cluster's
# `dataDirHostPath` for logs and crash reports. The instance approves it in
# `approve.createdPods`.
#
# Alerts: none here. ceph-cluster's CephHealthError and CephHealthWarning
# report a file system without metadata servers (MDS_ALL_DOWN) or with a
# damaged one.
#
# Limits: one data pool, no erasure coding, no mirroring, no NFS.
#
# `out`:
#   out.storageClassName  the class annotated as default, or the only one.
#   out.filesystem        the file system's name.
#
# root = the CephFilesystem.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  name = scope.instanceName;
  pools = import ../ceph-cluster/pools.nix {
    inherit
      scope
      lib
      kix
      availability
      ;
  };
  hasStandby = kix.availability.atLeast "pod" availability;

  # Rook names the pool <file system>-<data pool>.
  dataPool = "replicated";

  locked =
    map
      (path: {
        path = [ path ];
        use = "copies";
      })
      [
        "metadataPool"
        "dataPools"
      ]
    ++ [
      [ "preserveFilesystemOnDelete" ]
      {
        path = [
          "metadataServer"
          "activeCount"
        ];
        use = "metadataServers.active";
      }
      [
        "metadataServer"
        "activeStandby"
      ]
      {
        path = [
          "metadataServer"
          "resources"
        ];
        use = "metadataServers.resources";
      }
    ]
    ++ lib.optional (kix.availability.atLeast "node" availability) [
      "metadataServer"
      "placement"
      "topologySpreadConstraints"
    ];
in
{
  meta = {
    name = "ceph-filesystem";
    description = "Shared Ceph file system with StorageClasses for ReadWriteMany volumes";
    owner = "platform";
    defaultAliases = [ "cephFilesystem" ];
    lifecycle = "stateful";
  };

  assertions =
    {
      config,
      deps,
      clusterConfig,
      ...
    }:
    pools.assertions config
    ++ [
      (pools.podsFit {
        inherit clusterConfig;
        option = "metadataServers.active";
        pods = config.metadataServers.active * (if hasStandby then 2 else 1);
        what = "metadata servers, counting a standby for each";
      })
    ]
    ++
      map
        (message: {
          assertion = false;
          inherit message;
        })
        (
          kix.storage.snapshotClassProblems {
            optionPath = "config.volumeSnapshotClasses";
            classes = config.volumeSnapshotClasses;
            snapshotController = deps.snapshotController or null;
          }
        );

  options = pools.options // {
    metadataServers = {
      active = lib.mkOption {
        type = lib.types.ints.between 1 10;
        default = 1;
        description = "Active metadata servers. More than one shares the load of many busy directories. Each has a standby above availability `none`.";
      };
      # Rook warns below 4Gi (pkg/operator/ceph/file/mds/mds.go upstream).
      resources = kix.options.resources {
        requests = {
          cpu = "1";
          memory = "4Gi";
        };
        limits.memory = "4Gi";
      };
    };

    storageClasses = lib.mkOption {
      type = lib.types.attrsOf (
        kix.types.storageClass {
          provisioner = false;
          defaults.allowVolumeExpansion = true;
        }
      );
      default = { };
      defaultText = lib.literalExpression "{ <instance> = { }; }";
      example = {
        shared.reclaimPolicy = "Retain";
      };
      description = "StorageClasses for volumes on this file system, by class name. The class with the instance's name always exists, unless you replace all classes with `lib.mkForce`. The package sets the file system, the cluster, and the Secrets in `parameters`.";
    };
    volumeSnapshotClasses = lib.mkOption {
      type = lib.types.attrsOf kix.types.volumeSnapshotClass;
      default = { };
      example = {
        shared = { };
      };
      description = "VolumeSnapshotClasses for volumes on this file system, by class name. A snapshot stays in the same Ceph cluster, so it is not a backup.";
    };

    extraSpec = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        metadataServer.priorityClassName = "system-cluster-critical";
      };
      description = "Merged over the CephFilesystem spec. The build refuses the fields that this package sets.";
    };
  };

  # A default on the option itself would go away as soon as an instance adds a
  # class of its own, and a deploy with `--prune` would delete the first class.
  config.storageClasses.${name} = lib.mkDefault { };

  build =
    {
      self,
      config,
      clusterConfig,
      cephCluster,
      snapshotController ? null,
      ...
    }:
    let
      cluster = pools.use { inherit config cephCluster; };
      podLabels = cluster.podLabels // {
        app = "rook-ceph-mds";
        rook_file_system = name;
      };
      spread = lib.optionals (hasStandby || config.metadataServers.active > 1) (
        kix.availability.spreadConstraints {
          level = availability;
          selector = podLabels;
          topology = clusterConfig.cluster.topology;
        }
      );
      placement =
        lib.optionalAttrs (cluster.tolerations != [ ]) { inherit (cluster) tolerations; }
        // lib.optionalAttrs (spread != [ ]) { topologySpreadConstraints = spread; };
      volumes = pools.mkVolumeClasses {
        inherit
          self
          config
          clusterConfig
          cluster
          snapshotController
          ;
        type = "cephfs";
        fixed = pools.classParameters.cephfs {
          inherit cluster;
          fsName = name;
          pool = "${name}-${dataPool}";
        };
        requires = [ self.filesystem ];
      };
    in
    {
      filesystem = scope.mkCR cluster.crds.CephFilesystem {
        inherit name;
        requires = [ cephCluster ];
        spec = kix.mergeGuarded { inherit scope locked; } {
          metadataPool = pools.metadataPoolSpec { inherit config cluster; };
          dataPools = [ (pools.poolSpec { inherit config cluster; } // { name = dataPool; }) ];
          preserveFilesystemOnDelete = true;
          metadataServer = {
            activeCount = config.metadataServers.active;
            activeStandby = hasStandby;
            inherit (config.metadataServers) resources;
          }
          // lib.optionalAttrs (placement != { }) { inherit placement; };
        } config.extraSpec;
      };

      metadataServerPods = pools.daemonPods {
        what = "Ceph metadata server";
        inherit cluster;
      };

      inherit (volumes) classes snapshotClasses;

      root = {
        resource = self.filesystem;
        requires = builtins.attrValues self.classes ++ builtins.attrValues self.snapshotClasses;
        out = {
          inherit (volumes) storageClassName;
          filesystem = self.filesystem.out.name;
        };
      };
    };
}
