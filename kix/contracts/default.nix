# Build `kix.contracts` from the contract files beside this file.
#
# A contract says what a package publishes on `root.out` for other packages
# to read. `stable/` holds contracts that break only in a minor release.
# `experimental/` holds contracts that may break in any release. A package
# reaches them as `kix.contracts.<name>` and
# `kix.contracts.experimental.<name>`, where the name is the file's name.
#
# Each file is a function that returns the result of `mkContract`
# (`kix/lib/vocab/contract.nix`), so every contract has the same parts.
# The loader passes each file the few vocabulary helpers contracts use. It
# imports their files directly, because `kix/lib/vocab/default.nix` imports
# this file.
{ lib }:
let
  levels = import ../lib/core/levels.nix { inherit lib; };
  builder = import ../lib/vocab/contract.nix { inherit lib; };
  inherit (import ../lib/vocab/endpoints.nix { inherit lib; }) endpoints;
  inherit (import ../lib/vocab/secret-keys.nix { inherit lib; }) checkSecretKeys;
  inherit (import ../lib/vocab/operand-policy.nix { inherit lib; }) operandPolicy;

  load =
    level:
    levels.list {
      dir = ./. + "/${level}";
      keep = file: type: type == "regular" && lib.hasSuffix ".nix" file;
      load =
        path: file:
        let
          name = lib.removeSuffix ".nix" file;
        in
        lib.nameValuePair name (
          import path {
            inherit
              lib
              endpoints
              checkSecretKeys
              operandPolicy
              ;
            inherit (builder) credentialsField;
            mkContract = args: builder.mkContract (args // { here = "kix/contracts/${level}/${file}"; });
          }
        );
    };
in
levels.merge {
  prefix = "kix.contracts";
  noun = "contract";
  stable = load "stable";
  experimental = load "experimental";
  graduatedErrors.s3Bucket = {
    id = "K7486";
  };
}
