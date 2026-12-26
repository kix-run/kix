# clusters/test-loki-takeover/reader.nix: the loki package reading the bucket writer.nix
# filled, with retention off. writer.nix holds the header.
{ kix, packages }:
(import ./common.nix { inherit kix packages; }).reader {
  tenants = true;
  retention = "0s";
}
