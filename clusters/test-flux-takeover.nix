# clusters/test-flux-takeover.nix: Flux alone, to take over an installation by
# the Helm chart `flux2` in `flux-system`.
#
# The image controllers are on, because the chart turns them on. The Flux
# objects and what they deploy are not in the build: scripts/kind-flux-takeover.sh
# creates them before the takeover and checks that they come through it.
#
# Build:  kix check flux-takeover
# Kind:   scripts/kind-flux-takeover.sh

{ kix, packages }:

kix.buildCluster {
  name = "flux-takeover";
  modules = [
    kix.flavors.kind
    {
      cluster.availability.default = "none";

      # region:fluxTakeover
      instances.flux-system.flux = {
        package = packages.experimental.flux;
        approve.clusterAdmin = true;
        config = {
          imageReflectorController.enabled = true;
          imageAutomationController.enabled = true;
        };
      };
      # endregion:fluxTakeover
    }
  ];
}
