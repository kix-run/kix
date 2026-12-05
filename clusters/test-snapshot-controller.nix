# clusters/test-snapshot-controller.nix: snapshot-controller alone on a
# kind cluster with its default CNI.
#
# kind's local-path class has no CSI driver, so no snapshot is ever cut.
# The test exercises the common controller's own work instead. It binds a
# pre-provisioned VolumeSnapshotContent to the VolumeSnapshot that names it
# and adds both protection finalizers. When the snapshot is deleted, it
# annotates the content with volumesnapshot-being-deleted. The CSI driver's
# sidecar removes the content's finalizer, and kind has none, so a test
# removes that finalizer by hand. Version upgrades deploy the old package,
# write such a pair, deploy the new one, and check that the pair stays bound
# and that a new pair binds.
#
#   kind create cluster --name <name>
#   kix deploy snapshot-controller --context kind-<name> -y
#
# Build:  kix build snapshot-controller
# Kind:   scripts/kind-for-test.sh snapshot-controller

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
