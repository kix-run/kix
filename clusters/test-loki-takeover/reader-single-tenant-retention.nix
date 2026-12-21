# clusters/test-loki-takeover/reader-single-tenant-retention.nix:
# reader-retention.nix with tenants off. writer.nix holds the header.
{ kix, packages }:
(import ./common.nix { inherit kix packages; }).reader {
  tenants = false;
  retention = "720h";
}
