# clusters/test-loki-replicas/one.nix: the Loki of three.nix before it
# moves to several replicas, one pod on the claim of a `storage` instance
# and the same bucket. three.nix holds the header.
{ kix, packages }:
import ./common.nix {
  inherit kix packages;
  replicated = false;
}
