# clusters/test-loki-swap/microservices.nix: swap fixture, second build.
# The Loki of monolithic.nix run by loki-microservices, under the same
# instance name, on the same bucket and settings. monolithic.nix holds
# the header.
{ kix, packages }:
import ./common.nix {
  inherit kix packages;
  microservices = true;
  kind = false;
}
