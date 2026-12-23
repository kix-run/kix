# Options of ceph-cluster.
{
  lib,
  kix,
  releases,
  copiesType,
  defaultDataDir,
}:

let
  memoryAndCpu =
    cpu: memory: memoryLimit:
    kix.options.resources {
      requests = { inherit cpu memory; };
      limits.memory = memoryLimit;
    };

  device = lib.types.submodule {
    options = {
      path = lib.mkOption {
        type = lib.types.str;
        description = "Stable path of the disk or partition, under `/dev/disk/by-id/`, `/dev/disk/by-path/`, `/dev/disk/by-partuuid/`, or `/dev/disk/by-partlabel/`.";
      };
      deviceClass = lib.mkOption {
        type = lib.types.nullOr lib.types.nonEmptyStr;
        default = null;
        example = "nvme";
        description = "CRUSH device class of the disk, for pools that use only one kind of disk. Null lets Ceph detect `hdd`, `ssd`, or `nvme`. A later change has no effect on a disk that already holds data.";
      };
    };
  };
in
{
  release = lib.mkOption {
    type = lib.types.enum (builtins.attrNames releases);
    example = "20.2";
    description = "Ceph release series. The package picks the version in the series that it was tested with (`images`). It has no default, because Ceph cannot go back to an older series: a new version of Kix never moves the cluster to another series by itself.";
  };

  images = lib.mapAttrs (
    series:
    { tag, digest }:
    kix.options.image {
      repository = "quay.io/ceph/ceph";
      inherit tag digest;
      description = "Ceph image while `release` is \"${series}\". To run another version of the series, set `tag` and `digest`, so that every daemon runs the same build. Do not go back to an older version.";
    }
  ) releases;

  copies = lib.mkOption {
    type = copiesType;
    default = 3;
    description = "How many copies of the data Ceph keeps, each on its own disk, node, or zone, by the availability level. The `.mgr` pool uses it, and so does every ceph-block-pool, ceph-filesystem, and ceph-object-store that sets no `copies` of its own. A single disk needs `copies = 1`, and its loss then loses all data. Lowering it on a cluster with data deletes the other copies at once.";
  };

  dataDirHostPath = lib.mkOption {
    type = lib.types.str;
    default = defaultDataDir;
    defaultText = lib.literalExpression "\"/var/lib/rook/<namespace>\"";
    description = "Directory on each node for the monitors' databases, logs, and crash reports. No two Ceph clusters may share it. The API server refuses a change to it. It stays on the nodes when the cluster is deleted, and a new Ceph cluster does not start until you remove it.";
  };

  storage = {
    nodes = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.devices = lib.mkOption {
            type = lib.types.listOf (lib.types.coercedTo lib.types.str (path: { inherit path; }) device);
            default = [ ];
            description = "Disks and partitions of this node that Ceph takes over, one storage daemon (OSD) each.";
          };
        }
      );
      default = { };
      example = {
        node-a.devices = [ "/dev/disk/by-id/nvme-SAMSUNG_MZQL23T8_S64HNE0R500001" ];
        node-b.devices = [
          {
            path = "/dev/disk/by-id/ata-ST16000NM001G_ZL2A0001";
            deviceClass = "hdd";
          }
        ];
      };
      description = "The disks that hold the data, by node. The attribute name is the node's `kubernetes.io/hostname` label. Ceph takes over every listed disk. Rook skips a disk that is mounted, holds a file system, or belongs to another Ceph cluster.";
    };

    volumeSets = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            count = lib.mkOption {
              type = lib.types.ints.positive;
              description = "Number of volumes, one storage daemon (OSD) each. Lowering it removes no OSD.";
            };
            size = lib.mkOption {
              type = kix.types.quantity;
              example = "100Gi";
              description = "Size of each volume.";
            };
            storageClass = lib.mkOption {
              type = lib.types.nonEmptyStr;
              description = "StorageClass of the volumes. It must offer `volumeMode: Block`. Use `reclaimPolicy: Retain`, because deleting the CephCluster deletes the claims.";
            };
            portable = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Let an OSD move to another node with its volume. Set it only for network volumes, such as cloud disks. Ceph then counts each volume as its own host, so copies are kept apart by zone or not at all, and the build refuses it at availability `node`.";
            };
          };
        }
      );
      default = { };
      example = {
        data = {
          count = 3;
          size = "500Gi";
          storageClass = "cloud-ssd-retain";
        };
      };
      description = "Block volumes from an existing StorageClass that hold the data, for clusters without local disks.";
    };

    encrypted = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Encrypt data at rest with dm-crypt. It applies to disks and volumes that Ceph takes over after the change, and changes no existing one. The key of a disk is in the Ceph monitors, and the key of a volume is in a Secret in this namespace, so it protects a lost disk but not a lost cluster. Nodes with `storage.nodes` need the `lvm2` package installed.";
    };

    resources = memoryAndCpu "1" "4Gi" "4Gi";
  };

  monitors = {
    count = lib.mkOption {
      type = lib.types.ints.positive;
      description = "Ceph monitors. They need a majority to serve, so the number must be odd.";
    };
    volume = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            size = lib.mkOption {
              type = kix.types.quantity;
              default = "10Gi";
              description = "Size of each monitor's volume.";
            };
            storageClass = lib.mkOption {
              type = lib.types.nonEmptyStr;
              description = "StorageClass of the monitors' volumes. It cannot be one that this Ceph cluster provides.";
            };
          };
        }
      );
      default = null;
      description = "Keep the monitors' databases on volumes. Null keeps them under `dataDirHostPath` on the node, which ties each monitor to its node.";
    };
    resources = memoryAndCpu "1" "1Gi" "2Gi";
  };

  managers = {
    count = lib.mkOption {
      type = lib.types.enum [
        1
        2
      ];
      description = "Ceph managers. One is active, and the second takes over when it fails.";
    };
    resources = memoryAndCpu "500m" "512Mi" "1Gi";
  };

  encryptConnections = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Encrypt all Ceph traffic, including traffic from the nodes that mount volumes. Nodes need Linux 5.11 with either value. A change reaches a mounted volume only when it is mounted again.";
  };

  tolerations = lib.mkOption {
    type = lib.types.listOf kix.types.toleration;
    default = [ ];
    description = "Taints that every Ceph pod tolerates.";
  };

  dashboard.enabled = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Serve the Ceph dashboard inside the cluster over HTTP on port 7000. The user is `admin`, and the `dashboardPassword` dependency gives the password. An administrator of the dashboard can delete data.";
  };

  metrics = kix.options.monitor;

  extraSpec = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      crashCollector.daysToRetain = 30;
    };
    description = "Merged over the CephCluster spec. The build refuses fields that this package sets, and fields that select disks by pattern, erase disks, or skip Ceph's safety checks.";
  };
}
