# clusters/test-loki-takeover/reader-single-tenant.nix: reader.nix with tenants
# off. writer.nix holds the header.
{ kix, packages }:
(import ./common.nix { inherit kix packages; }).reader {
  tenants = false;
  retention = "0s";
}
