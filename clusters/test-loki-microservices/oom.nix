# clusters/test-loki-microservices/oom.nix: the cluster of main.nix with a
# querier memory limit of 160Mi, which a query over many lines exceeds.
# main.nix holds the header.
{ kix, packages }:
import ./common.nix {
  inherit kix packages;
  querierMemory = "160Mi";
}
