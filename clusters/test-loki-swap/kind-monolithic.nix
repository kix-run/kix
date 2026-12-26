# clusters/test-loki-swap/kind-monolithic.nix: monolithic.nix with Cilium
# and default deny, for the kind run that monolithic.nix describes.
{ kix, packages }:
import ./common.nix {
  inherit kix packages;
  microservices = false;
  kind = true;
}
