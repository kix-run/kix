# clusters/test-rook-ceph.nix: a Ceph cluster on three nodes, with a block
# pool, a shared file system, and an object store, and probes that use each.
#
# DO NOT DEPLOY THIS TO KIND. A kind node shares the /dev of the machine it
# runs on, and Ceph takes over disks. The cluster runs on three virtual
# machines named node-a, node-b, and node-c. Each has 4 CPUs, 6 GB of
# memory, NixOS with Linux 5.11 or later, k3s without Flannel, kube-proxy,
# and Traefik, and one empty 6 GB virtio disk with the serial `ceph-disk`,
# which udev shows as /dev/disk/by-id/virtio-ceph-disk.
#
# What it covers:
#   - availability "node": three monitors, two managers, three OSDs, three
#     copies on three nodes, a standby metadata server, and two gateways
#   - Cilium with default-deny network policies, and encrypted Ceph traffic
#   - block-probe writes to a ReadWriteOnce volume, shared-probe writes to a
#     ReadWriteMany volume from two nodes, and uploads-probe uses an S3 bucket
#   - VolumeSnapshotClasses for both kinds of volume
#   - the dashboard with a password from a Secret
#   - the alerts (test-rook-ceph.rules-test.yaml)
#
# The memory requests are lower than the packages' defaults, so that
# everything fits. Ceph reports no problem below them on an idle cluster of
# this size, but use the defaults for real data.
#
# Build:  kix build rook-ceph
# Deploy: kix deploy rook-ceph --timeout 30m --context <the VMs' context>,
#         with SOPS_AGE_KEY_FILE=clusters/dev-secrets/age-key.txt

{ kix, packages }:

let
  approvals = import ./approvals.nix;
  inherit (packages) experimental;

  # NixOS keeps its kernel modules outside /lib/modules, and its programs in
  # /nix.
  nixosVolume = name: hostPath: mountPath: {
    volume = {
      inherit name;
      hostPath.path = hostPath;
    };
    mount = {
      inherit name mountPath;
      readOnly = true;
    };
  };
  nixosVolumes = [
    (nixosVolume "host-nix" "/nix" "/nix")
    (nixosVolume "lib-modules" "/run/current-system/kernel-modules/lib/modules" "/lib/modules")
  ];

  small = cpu: memory: memoryLimit: {
    requests = { inherit cpu memory; };
    limits.memory = memoryLimit;
  };
in

kix.buildCluster {
  name = "rook-ceph";
  modules = [
    (approvals.cilium { })
    (approvals.rook-ceph-operator {
      namespace = "rook-ceph";
      name = "rook-ceph-operator";
      extraHostPaths = map (v: v.volume.hostPath.path) nixosVolumes;
    })
    (approvals.ceph-cluster {
      namespace = "ceph";
      name = "ceph";
    })
    (approvals.ceph-daemons {
      namespace = "ceph";
      name = "ceph-shared";
    })
    (approvals.ceph-daemons {
      namespace = "ceph";
      name = "objects";
    })
    kix.flavors.k3s

    (
      { ref, lib, ... }:
      {
        # Several nodes and no zones, so every instance gets availability
        # "node".
        cluster.capabilities.multiNode = true;
        cluster.capabilities.availabilityZones = [ ];
        cluster.nodes = lib.genAttrs [ "node-a" "node-b" "node-c" ] (_: { });
        cluster.roles.cni.binding = "absent";
        networkPolicy.enable = true;

        # Every rule set, so the packages are held to all of them.
        scorecard = {
          enable = true;
          rules = kix.rules;
          exceptions =
            map
              (rule: {
                inherit rule;
                namespace = "kube-system";
                level = "info";
                reason = "Cilium is not under test in this cluster.";
              })
              [
                "architecture.*"
                "governance.*"
                "reliability.*"
                "security.readOnlyRootfs"
              ];
        };

        instances.kube-system.cilium = {
          package = experimental.cilium;
          config.values = {
            kubeProxyReplacement = true;
            k8sServiceHost = "127.0.0.1";
            k8sServicePort = 6444;
          };
        };

        instances.monitoring.prometheus-operator.package = experimental.prometheus-operator;
        instances.snapshots.snapshot-controller.package = experimental.snapshot-controller;

        instances.rook-ceph.rook-ceph-operator = {
          package = experimental.rook-ceph-operator;
          config.csi.nodePlugin.volumes = nixosVolumes;
        };

        instances.ceph = {
          ceph = {
            package = experimental.ceph-cluster;
            deps.dashboardPassword = ref.ceph.rook-ceph-dashboard-password;
            config = {
              release = "20.2";
              storage = {
                nodes = lib.genAttrs [ "node-a" "node-b" "node-c" ] (_: {
                  devices = [ "/dev/disk/by-id/virtio-ceph-disk" ];
                });
                resources = small "200m" "2Gi" "3Gi";
              };
              monitors.resources = small "100m" "512Mi" "1Gi";
              managers.resources = small "100m" "512Mi" "1Gi";
              dashboard.enabled = true;
            };
          };
          rook-ceph-dashboard-password = {
            package = packages.secret;
            config.stringData.password = "test-only-dashboard-password";
          };

          ceph-block = {
            package = experimental.ceph-block-pool;
            config.volumeSnapshotClasses.ceph-block = { };
          };
          ceph-shared = {
            package = experimental.ceph-filesystem;
            config = {
              metadataServers.resources = small "100m" "1Gi" "2Gi";
              volumeSnapshotClasses.ceph-shared = { };
            };
          };
          objects = {
            package = experimental.ceph-object-store;
            config.gateways.resources = small "100m" "512Mi" "1Gi";
          };
        };

        instances.apps = {
          block-volume = {
            package = packages.persistent-volume-claim;
            config = {
              size = "1Gi";
              storageClassName = "ceph-block";
            };
          };
          block-probe = {
            package = import ./volume-probe.nix { shared = false; };
            deps.storage = ref.apps.block-volume;
          };
          shared-volume = {
            package = packages.persistent-volume-claim;
            config = {
              size = "1Gi";
              storageClassName = "ceph-shared";
              accessModes = [ "ReadWriteMany" ];
            };
          };
          shared-probe = {
            package = import ./volume-probe.nix { shared = true; };
            deps.storage = ref.apps.shared-volume;
          };

          uploads = {
            package = experimental.ceph-object-bucket;
            deps.cephObjectStore = ref.ceph.objects;
            deps.accessKey = ref.apps.uploads-key;
            config = {
              lifecycle.expireAfterDays = 7;
              quota.maxSize = "1Gi";
            };
          };
          uploads-key = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/ceph-uploads-key.sops.yaml;
              keys = [
                "accessKeyId"
                "secretAccessKey"
              ];
            };
          };
          uploads-probe = {
            package = import ./s3-bucket-probe.nix { write = true; };
            deps.s3Bucket = ref.apps.uploads;
          };
        };
      }
    )
  ];
}
