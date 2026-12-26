# clusters/test-loki-takeover/reader-retention.nix: reader.nix with retention
# on. writer.nix holds the header.
{ kix, packages }:
(import ./common.nix { inherit kix packages; }).reader {
  tenants = true;
  retention = "720h";
}
