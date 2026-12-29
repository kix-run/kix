# Tests for kix.checksums (vocab/checksums.nix).

{ kixlib, ... }:

{
  # Null and a Secret without a content hash get no annotation.
  lib-checksums-skip-what-has-no-hash =
    let
      annotations = kixlib.checksums {
        config.out.contentHash = "abc";
        smtp = null;
        reference.out.name = "written-elsewhere";
      };
    in
    annotations == { "checksum/config" = "abc"; } || throw "checksums: ${builtins.toJSON annotations}";
}
