# Options of rook-ceph-operator.
{
  lib,
  kix,
  release,
  csiOperatorRelease,
}:

let
  # Return the option for one image of the CSI driver pods. The Ceph CSI
  # operator reads these images from a ConfigMap, which has no field for a
  # pull policy.
  csiImage =
    repository: tag: digest: description:
    kix.options.image {
      inherit
        repository
        tag
        digest
        description
        ;
    };
in
{
  image = kix.options.image {
    repository = "docker.io/rook/ceph";
    tag = release;
    digest = "sha256:732c75041f88342cc3c792b0eeefc30d0a97e7a993893e310db5c0d6b200f852";
    description = "Rook operator image. Its major.minor must be the package's release.";
  };

  # Requests are the values of Rook's Helm chart. The chart sets no CPU limit.
  resources = kix.options.resources {
    requests = {
      cpu = "200m";
      memory = "128Mi";
    };
    limits = {
      memory = "512Mi";
    };
  };

  settings = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    default = { };
    example = {
      ROOK_LOG_LEVEL = "DEBUG";
      ROOK_CEPH_COMMANDS_TIMEOUT_SECONDS = "30";
    };
    description = "Entries for the operator's ConfigMap `rook-ceph-operator-config`, as listed in Rook's `operator.yaml`. The operator reads changes without a restart. Entries this package sets itself fail the build with the reason.";
  };

  metrics = kix.options.monitor;

  csiOperator = {
    image = kix.options.image {
      repository = "quay.io/cephcsi/ceph-csi-operator";
      tag = csiOperatorRelease;
      digest = "sha256:201d76d69b85654f4d1260e59eb4cfc7e5abce4fbb718caf22ddcf2d68863b9c";
      description = "Image of the Ceph CSI operator, which runs the CSI driver pods. Its major.minor must be the one this Rook release ships.";
    };
    # Rook's csi-operator.yaml, with a memory limit that leaves room for a
    # cluster with many Secrets and ConfigMaps in the controller's cache.
    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "64Mi";
      };
      limits = {
        cpu = "500m";
        memory = "256Mi";
      };
    };
  };

  csi = {
    rbd.enabled = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run the RBD CSI driver, which `ceph-block-pool` needs for its StorageClasses.";
    };
    cephfs.enabled = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run the CephFS CSI driver, which `ceph-filesystem` needs for its StorageClasses.";
    };

    kubeletDir = lib.mkOption {
      type = lib.types.strMatching "/.+";
      default = "/var/lib/kubelet";
      description = "The kubelet's root directory on every node. Some distributions move it, such as k0s (`/var/lib/k0s/kubelet`).";
    };

    controllerPlugin = {
      replicas = lib.mkOption {
        type = lib.types.ints.positive;
        description = "Pods of each driver's controller, which creates, resizes, and snapshots volumes. They elect a leader, and no two run on one node.";
      };
      tolerations = lib.mkOption {
        type = lib.types.listOf kix.types.toleration;
        default = [ ];
        description = "Taints the driver controllers tolerate.";
      };
      resources = {
        plugin = kix.options.resources {
          requests = {
            cpu = "50m";
            memory = "128Mi";
          };
          limits.memory = "1Gi";
        };
        sidecars = kix.options.resources {
          requests = {
            cpu = "10m";
            memory = "64Mi";
          };
          limits.memory = "256Mi";
        };
      };
    };

    nodePlugin = {
      tolerations = lib.mkOption {
        type = lib.types.listOf kix.types.toleration;
        default = [ ];
        example = [ { operator = "Exists"; } ];
        description = "Taints the node plugins tolerate. A pod can use a Ceph volume only on a node that runs the node plugin, so list the taints of every node whose pods use one.";
      };
      volumes = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              volume = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                description = "A pod volume, with its `name`.";
              };
              mount = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                description = "The volume mount for that volume, with the same `name`.";
              };
            };
          }
        );
        default = [ ];
        example = [
          {
            volume = {
              name = "host-nix";
              hostPath.path = "/nix";
            };
            mount = {
              name = "host-nix";
              mountPath = "/nix";
              readOnly = true;
            };
          }
          {
            volume = {
              name = "lib-modules";
              hostPath.path = "/run/current-system/kernel-modules/lib/modules";
            };
            mount = {
              name = "lib-modules";
              mountPath = "/lib/modules";
              readOnly = true;
            };
          }
        ];
        description = "Extra volumes for the node plugins (`driverSpecDefaults.nodePlugin.volumes`). NixOS nodes need the two volumes in the example, because the drivers load the `rbd` and `ceph` kernel modules and NixOS keeps modules outside `/lib/modules`.";
      };
      resources = {
        plugin = kix.options.resources {
          requests = {
            cpu = "50m";
            memory = "128Mi";
          };
          limits.memory = "1Gi";
        };
        registrar = kix.options.resources {
          requests = {
            cpu = "10m";
            memory = "32Mi";
          };
          limits.memory = "128Mi";
        };
      };
    };

    images = {
      plugin =
        csiImage "quay.io/cephcsi/cephcsi" "v3.18.2"
          "sha256:55eac6e7afc3e48c545bb4f4686ddd068a9db9528726e1aed2babd85de861544"
          "Ceph CSI driver image.";
      provisioner =
        csiImage "registry.k8s.io/sig-storage/csi-provisioner" "v6.3.0"
          "sha256:a4b0b1a37605b7b04a293e136edf7006ec1786a8eb3f4e5a945f81d667dcc371"
          "csi-provisioner sidecar image.";
      attacher =
        csiImage "registry.k8s.io/sig-storage/csi-attacher" "v4.13.0"
          "sha256:d1a26170efed45491074ca4545c81844eee2b9043fb885ac01fb4aed6f8b72d2"
          "csi-attacher sidecar image.";
      resizer =
        csiImage "registry.k8s.io/sig-storage/csi-resizer" "v2.2.1"
          "sha256:ea1d25e23479000c7e8eeb92d827df66258df4e482ca054c5e7ce3fc0f5c41a5"
          "csi-resizer sidecar image.";
      snapshotter =
        csiImage "registry.k8s.io/sig-storage/csi-snapshotter" "v8.6.0"
          "sha256:42af0929bcd60a43499825c078a60ff0534e08af8fbeb283aa391be40feb9f3e"
          "csi-snapshotter sidecar image, used only with a snapshot controller in the cluster.";
      registrar =
        csiImage "registry.k8s.io/sig-storage/csi-node-driver-registrar" "v2.18.0"
          "sha256:b7fefd08651f00ac4df1a196ed4c621c2451fbb899297fe9fad9e36c667af0c0"
          "csi-node-driver-registrar sidecar image.";
    };
  };
}
