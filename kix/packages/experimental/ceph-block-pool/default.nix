# ceph-block-pool: a replicated pool of a ceph-cluster (CephBlockPool) and
# the StorageClasses for block volumes from it.
#
# Volumes are RADOS block devices (RBD). A file system volume is
# ReadWriteOnce. For a volume that several nodes write to, use
# ceph-filesystem.
#
# Minimal instance, in the namespace of the ceph-cluster:
#
#   instances.ceph.ceph-block.package = packages.experimental.ceph-block-pool;
#
# It makes one StorageClass with the instance's name. To make it the
# cluster's default class, set the annotation
# storageclass.kubernetes.io/is-default-class = "true" on it in
# `storageClasses`.
#
# Copies: as many as `copies` of the ceph-cluster, which is 3 by default, on
# separate disks ("none" and "pod"), nodes ("node"), or zones ("zone"). The build
# refuses a number the ceph-cluster cannot place. Raising `copies` or changing
# the level moves data in the background. Lowering `copies` deletes the other
# copies at once.
#
# Renaming the instance makes a new, empty pool and a new StorageClass. Existing
# volumes stay in the old pool.
#
# What deleting destroys: a claim's volume, when the claim is deleted and its
# class has reclaimPolicy Delete (the default). When the instance is gone and
# a deploy runs with `--prune`, Kix deletes the CephBlockPool, and Rook holds
# the deletion until the pool has no volumes or snapshots
# (handleDeletionBlocked in pkg/operator/ceph/pool/controller.go upstream).
# The deploy then fails and the data stays. Do not set the annotation
# rook.io/force-deletion: it tells Rook to delete every volume and snapshot
# in the pool.
#
# Dependencies:
#   cephCluster                    in the same namespace.
#   snapshotController (optional)  for `volumeSnapshotClasses`.
#
# Node requirements: the `rbd` kernel module (see rook-ceph-operator).
#
# Alerts: none here. ceph-cluster's alerts cover every pool.
#
# Limits: no erasure coding, no mirroring, and no volume encryption by the
# CSI driver (`storage.encrypted` of ceph-cluster encrypts the disks).
#
# `out`:
#   out.storageClassName  the class annotated as default, or the only one.
#   out.pool              the pool's name.
#
# root = the CephBlockPool.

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
in
{
  meta = {
    name = "ceph-block-pool";
    description = "Ceph pool with StorageClasses for ReadWriteOnce block volumes";
    owner = "platform";
    defaultAliases = [ "cephBlockPool" ];
    lifecycle = "stateful";
  };

  assertions =
    { config, deps, ... }:
    pools.assertions config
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

  deps.cephCluster.instanceOf = pools.instanceOf;

  options = pools.options // {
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
        ceph-block.annotations."storageclass.kubernetes.io/is-default-class" = "true";
        ceph-block-retain.reclaimPolicy = "Retain";
      };
      description = "StorageClasses for volumes from this pool, by class name. The class with the instance's name always exists, unless you replace all classes with `lib.mkForce`. `parameters` takes the RBD driver's own settings, such as `\"csi.storage.k8s.io/fstype\"` (ext4 by default) and `imageFeatures`. The package sets the pool, the cluster, and the Secrets.";
    };
    volumeSnapshotClasses = lib.mkOption {
      type = lib.types.attrsOf kix.types.volumeSnapshotClass;
      default = { };
      example = {
        ceph-block = { };
      };
      description = "VolumeSnapshotClasses for volumes from this pool, by class name. A snapshot stays in the same Ceph cluster, so it is not a backup.";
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
      withDefaults = config // {
        storageClasses = lib.mapAttrs (
          _: v:
          v
          // {
            parameters = {
              imageFeatures = "layering";
              "csi.storage.k8s.io/fstype" = "ext4";
            }
            // v.parameters;
          }
        ) config.storageClasses;
      };
      volumes = pools.mkVolumeClasses {
        inherit
          self
          clusterConfig
          cluster
          snapshotController
          ;
        config = withDefaults;
        type = "rbd";
        fixed = pools.classParameters.rbd {
          inherit cluster;
          pool = name;
        };
        requires = [ self.pool ];
      };
    in
    {
      pool = scope.mkCR cluster.crds.CephBlockPool {
        inherit name;
        requires = [ cephCluster ];
        spec = pools.poolSpec { inherit config cluster; };
      };

      inherit (volumes) classes snapshotClasses;

      root = {
        resource = self.pool;
        requires = builtins.attrValues self.classes ++ builtins.attrValues self.snapshotClasses;
        out = {
          inherit (volumes) storageClassName;
          pool = self.pool.out.name;
        };
      };
    };
}
