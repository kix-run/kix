# Approvals for the packages whose pods use a node's resources, shared by
# the clusters in this folder. Each entry takes the instance's namespace and
# name and returns a cluster module that sets the instance's `approve`.
#
# The repository's flake raises every scorecard rule to `error`
# (`scorecard.maxDefaultLevel`), so an instance whose software runs as root
# also accepts `security.nonRoot` here. At the default level the rule warns.
let
  # Accept `security.nonRoot` for every container of an instance.
  rootAccepted = namespace: name: reason: {
    scorecard.exceptions = [
      {
        rule = "security.nonRoot";
        instance = "${namespace}/${name}";
        accept = true;
        inherit reason;
      }
    ];
  };

  # Return a module that approves `approve` for the instance and, with a
  # `root` reason, accepts `security.nonRoot` for it.
  approval =
    {
      approve,
      root ? null,
    }:
    {
      namespace,
      name,
    }:
    {
      imports = [
        { instances.${namespace}.${name}.approve = approve; }
      ]
      ++ (if root == null then [ ] else [ (rootAccepted namespace name root) ]);
    };

  rw = path: {
    inherit path;
    write = true;
  };
in
{
  inherit rootAccepted;

  # The chart's agent, envoy, and operator pods. `cgroupRoot` is where the
  # agent mounts the cgroup filesystem: its own folder by default, or the
  # node's when `cgroup.autoMount.enabled` is false.
  cilium =
    {
      namespace ? "kube-system",
      name ? "cilium",
      cgroupRoot ? "/run/cilium/cgroupv2",
    }:
    approval {
      approve = {
        privileged = true;
        hostNetwork = true;
        seccompProfile = true;
        appArmorProfile = true;
        seLinuxOptions = [ "spc_t" ];
        capabilities = [
          "NET_ADMIN"
          "NET_RAW"
          "IPC_LOCK"
          "SYS_MODULE"
          "SYS_ADMIN"
          "SYS_RESOURCE"
          "SYSLOG"
          "SYS_PTRACE"
        ];
        hostPorts = [
          9879
          9964
          9234
        ];
        hostPath = [
          (rw "/var/run/cilium")
          (rw "/var/run/netns")
          (rw "/sys/fs/bpf")
          (rw "/proc")
          (rw cgroupRoot)
          (rw "/opt/cni/bin")
          (rw "/etc/cni/net.d")
          "/lib/modules"
          (rw "/run/xtables.lock")
        ];
      };
      root = "The agent loads BPF programs and writes the node's CNI configuration as root.";
    } { inherit namespace name; };

  node-exporter = approval {
    approve = {
      hostNetwork = true;
      hostPID = true;
      hostPath = [ "/" ];
    };
  };

  # loki-logs and clickhouse-logs share the Vector agent.
  vectorAgent = approval {
    approve.hostPath = [
      "/var/log"
      (rw "/var/lib/vector")
    ];
    root = "The kubelet writes pod logs as root with mode 0640.";
  };

  mayastor = approval {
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
    root = "The I/O engine and CSI node plugin attach block devices on the node.";
  };

  # `kubeletDir` and `encrKeysDir` are the package's `node` options.
  zfs-localpv =
    {
      namespace,
      name,
      kubeletDir ? "/var/lib/kubelet",
      encrKeysDir ? null,
    }:
    approval {
      approve = {
        privileged = true;
        hostPath = [
          (rw "/dev")
          "/"
          (rw kubeletDir)
        ]
        ++ (if encrKeysDir == null then [ ] else [ (rw encrKeysDir) ]);
      };
      root = "The CSI node plugin runs zfs commands against the node's pool.";
    } { inherit namespace name; };

  smartctl-exporter = approval {
    approve = {
      privileged = true;
      hostPath = [ (rw "/dev") ];
    };
    root = "smartctl reads SMART data from the node's block devices.";
  };

  falco = approval {
    approve = {
      appArmorProfile = true;
      capabilities = [
        "BPF"
        "PERFMON"
        "SYS_RESOURCE"
        "SYS_PTRACE"
      ];
      hostPath = [
        "/proc"
        "/etc"
        "/sys/kernel/tracing"
        "/run/containerd"
        "/run/crio"
        "/run/k3s/containerd"
      ];
    };
    root = "The eBPF probe is loaded by root.";
  };

  spegel = approval {
    approve.hostPath = [
      (rw "/etc/containerd/certs.d")
      (rw "/run/containerd/containerd.sock")
      "/var/lib/containerd/io.containerd.content.v1.content"
      (rw "/var/lib/spegel")
    ];
    root = "The registry reads the containerd socket and content store, which root owns.";
  };

  datadog-agent = approval {
    approve.createdPods.hostPath = [
      "/proc"
      "/sys/fs/cgroup"
      "/var/log/pods"
      "/var/run"
    ];
  };

  kubevirt = approval {
    approve.createdPods = {
      privileged = true;
      hostPID = true;
    };
  };

  tailscale = approval { approve.createdPods.privileged = true; };

  # The pods Rook creates for a ceph-cluster. `dataDir` is the package's
  # `dataDirHostPath` option, `nodes` says whether it sets `storage.nodes`,
  # and `encrypted` is `storage.encrypted`.
  ceph-cluster =
    {
      namespace,
      name,
      dataDir ? "/var/lib/rook/${namespace}",
      nodes ? true,
      encrypted ? false,
    }:
    approval {
      approve.createdPods = {
        privileged = true;
        hostPath = [
          dataDir
          "/dev"
          "/run/udev"
        ]
        ++ (if nodes then [ "/" ] else [ ]);
      }
      // (if encrypted then { hostIPC = true; } else { });
    } { inherit namespace name; };

  # The metadata server and gateway pods Rook creates for a ceph-filesystem
  # or a ceph-object-store. `dataDir` is the ceph-cluster's
  # `dataDirHostPath`.
  ceph-daemons =
    {
      namespace,
      name,
      dataDir ? "/var/lib/rook/${namespace}",
    }:
    approval { approve.createdPods.hostPath = [ dataDir ]; } { inherit namespace name; };

  # The Ceph CSI driver pods. `kubeletDir` is the package's
  # `csi.kubeletDir` option, `rbd` its `csi.rbd.enabled`, and
  # `extraHostPaths` lists the host paths of `csi.nodePlugin.volumes`.
  rook-ceph-operator =
    {
      namespace,
      name,
      kubeletDir ? "/var/lib/kubelet",
      rbd ? true,
      extraHostPaths ? [ ],
    }:
    approval {
      approve.createdPods = {
        privileged = true;
        capabilities = [ "SYS_ADMIN" ];
        hostNetwork = true;
        hostPath = [
          "/dev"
          "/sys"
          "/lib/modules"
          "/run/mount"
          kubeletDir
        ]
        ++ extraHostPaths;
      }
      // (if rbd then { hostPID = true; } else { });
    } { inherit namespace name; };

  # The server's cluster-admin binding, and the node agent when it is on.
  velero =
    {
      namespace,
      name,
      nodeAgent ? true,
    }:
    approval {
      approve = {
        clusterAdmin = true;
      }
      // (if nodeAgent then { hostPath = [ (rw "/var/lib/kubelet") ]; } else { });
      root =
        if nodeAgent then "node-agent reads volume files that any user on the node may own." else null;
    } { inherit namespace name; };

  # kustomize-controller and helm-controller apply whatever the sources hold.
  flux = approval { approve.clusterAdmin = true; };
}
