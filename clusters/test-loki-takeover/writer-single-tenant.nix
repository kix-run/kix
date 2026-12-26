# clusters/test-loki-takeover/writer-single-tenant.nix: writer.nix with tenants
# off. writer.nix holds the header.
{ kix, packages }: (import ./common.nix { inherit kix packages; }).writer { tenants = false; }
