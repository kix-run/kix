# Tests for `kix.webhookCheck` (vocab/webhook-check.nix). The units of the
# operators that use it test the rendered Job. A source test refuses the same
# Job written by hand in a package.

{ lib, ... }:

let
  inherit (import ../source-lines.nix { inherit lib; }) nixFiles code;

  # stackgres-operator checks that the answer carries the webhook's
  # annotation, which needs a script.
  byScript = "stackgres-operator/default.nix";

  handWritten = lib.concatMap (
    file:
    lib.optional (
      !(lib.hasSuffix byScript (toString file))
      && lib.any (line: lib.hasInfix "--dry-run=server" (code line)) (
        lib.splitString "\n" (builtins.readFile file)
      )
    ) (toString file)
  ) (nixFiles ../../../packages);
in
{
  webhook-check-not-by-hand =
    handWritten == [ ]
    || throw "use kix.webhookCheck instead of a dry-run Job written by hand in: ${builtins.concatStringsSep ", " handWritten}";
}
