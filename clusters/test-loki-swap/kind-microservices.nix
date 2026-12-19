# clusters/test-loki-swap/kind-microservices.nix: microservices.nix with
# Cilium and default deny, for the kind run that monolithic.nix describes.
{ kix, packages }:
import ./common.nix {
  inherit kix packages;
  microservices = true;
  kind = true;
}
