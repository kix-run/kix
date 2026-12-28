# clusters/test-rook-ceph.nix: the cluster of ceph-test-cluster.nix on three
# virtual machines with k3s and NixOS.
#
# The machines are named node-a, node-b, and node-c. Each has 4 CPUs, 6 GB of
# memory, NixOS with Linux 5.11 or later, k3s without Flannel, kube-proxy,
# and Traefik, and one empty 6 GB virtio disk with the serial `ceph-disk`,
# which udev shows as /dev/disk/by-id/virtio-ceph-disk. The clusters
# test-ceph-*.nix run on kind.
#
# test-rook-ceph.rules-test.yaml tests the alerts.
#
# Build:  kix build rook-ceph
# Deploy: kix deploy rook-ceph --timeout 30m --context <the VMs' context>,
#         with SOPS_AGE_KEY_FILE=clusters/dev-secrets/age-key.txt

{ kix, packages }:

let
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
in

import ./ceph-test-cluster.nix {
  name = "rook-ceph";
  release = "20.2";
  device = _: "/dev/disk/by-id/virtio-ceph-disk";
  extraHostPaths = map (v: v.volume.hostPath.path) nixosVolumes;
  modules = [
    kix.flavors.k3s
    {
      instances.kube-system.cilium.config.values = {
        kubeProxyReplacement = true;
        k8sServiceHost = "127.0.0.1";
        k8sServicePort = 6444;
      };
      instances.rook-ceph.rook-ceph-operator.config.csi.nodePlugin.volumes = nixosVolumes;
    }
  ];
} { inherit kix packages; }
