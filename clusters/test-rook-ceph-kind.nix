# clusters/test-rook-ceph-kind.nix: the Ceph cluster of test-rook-ceph.nix on
# kind. Only for a machine that is thrown away: its nodes share the disks of
# the machine, and Ceph takes them over.

{ kix, packages }:

let
  approvals = import ./approvals.nix;
  inherit (packages) experimental;

  small = cpu: memory: memoryLimit: {
    requests = { inherit cpu memory; };
    limits.memory = memoryLimit;
  };
in

kix.buildCluster {
  name = "rook-ceph-kind";
  modules = [
    (approvals.cilium { })
    (approvals.rook-ceph-operator {
      namespace = "rook-ceph";
      name = "rook-ceph-operator";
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
    kix.flavors.kind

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

        instances.kube-system.cilium.package = experimental.cilium;

        instances.monitoring.prometheus-operator.package = experimental.prometheus-operator;
        instances.snapshots.snapshot-controller.package = experimental.snapshot-controller;

        instances.rook-ceph.rook-ceph-operator.package = experimental.rook-ceph-operator;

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
