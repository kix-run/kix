# Check the keys a secret dependency declares (`kix.checkSecretKeys`).
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) failOf;

  # Validate that a secret dependency `dep` declares all required `keys` (and
  # at least one key group in `anyOf` when set) in `dep.out.keys`, then return
  # `dep`. Read `keyRef` through the returned value so validation runs first.
  # `arg` is the name the package takes `dep` under, and the error names it
  # as the dependency of the instance in `scope`.
  checkSecretKeys =
    {
      scope ? null,
      arg,
      dep,
      keys ? [ ],
      anyOf ? null,
    }:
    let
      declared = if dep.out.keys or null == null then [ ] else dep.out.keys;
      missingOf = names: builtins.filter (k: !(builtins.elem k declared)) names;
      missingKeys = missingOf keys;
      groupMet = anyOf == null || builtins.any (group: missingOf group == [ ]) anyOf;
      showGroup = group: "[${lib.concatStringsSep ", " group}]";
      wanted =
        lib.optional (missingKeys != [ ]) (lib.concatStringsSep ", " missingKeys)
        ++ lib.optional (!groupMet) "one of ${lib.concatMapStringsSep " or " showGroup anyOf}";
      declaredText = if declared == [ ] then "no keys" else lib.concatStringsSep ", " declared;
      scopeFail = failOf "checkSecretKeys" scope;
    in
    if dep == null || wanted == [ ] then
      builtins.seq scopeFail dep
    else
      scopeFail {
        dependency = arg;
        message = "deps.${arg} resolved to secret \"${dep.out.name}\", which declares ${declaredText}; this package reads ${lib.concatStringsSep " and " wanted}.";
        fix = "Add them to that instance's keys (a SOPS secret lists them in keys), or wire another secret with deps.${arg} = ref.<ns>.<instance>.";
      };
in
{
  inherit checkSecretKeys;
}
