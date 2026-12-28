# clusters/ceph-on-kind.nix: the cluster of ceph-test-cluster.nix on kind.
#
# It runs only on a GitHub-hosted runner. Kind nodes share the /dev of the
# machine they run on, and Ceph takes over disks. scripts/kind-ceph-disks.sh
# gives each node an empty disk, and refuses to run on any other machine.

{ name, release }:

{ kix, packages }:

import ./ceph-test-cluster.nix {
  inherit name release;
  device = node: "/dev/disk/by-id/ceph-${node}";
  modules = [ kix.flavors.kind ];
} { inherit kix packages; }
