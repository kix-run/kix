# clusters/test-snapshot-controller.nix: snapshot-controller alone on a
# kind cluster with its default CNI.
#
# kind's local-path class has no CSI driver, so no snapshot is ever cut.
# The test exercises the common controller's own work instead: it binds a
# pre-provisioned VolumeSnapshotContent to the VolumeSnapshot that names it,
# and it adds and removes the protection finalizers when either is deleted.
# Version upgrades deploy the old package, write such a pair, deploy the new
# one, and check that the pair stays bound and that a new pair binds.
#
#   kind create cluster --name <name>
#   kix deploy snapshot-controller --context kind-<name> -y
#
# Build:  kix build snapshot-controller

{ kix, packages }:

kix.buildCluster {
  name = "snapshot-controller";
  modules = [
    kix.flavors.kind

    {
      namespaces.storage = { };

      instances.storage.snapshot-controller.package = packages.experimental.snapshot-controller;
    }
  ];
}
