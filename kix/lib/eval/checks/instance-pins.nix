# Reject instance pins that target an instance the cluster does not have,
# or an import, so that a stale pin cannot go unused without notice. A pin
# file with instance pins belongs to one cluster.
{ lib }:

let
  inherit (import ../../core/error.nix { inherit lib; }) fail;
  packageLib = import ../../core/package.nix { inherit lib; };
  inherit (import ../helpers.nix { inherit lib; }) parseInstKey;
in
{
  # The cluster's name, its pin file (`kix.pins`, or null), every instance
  # by namespace, and the function that shows a pin file's path.
  clusterName,
  pins,
  mergedInstances,
  relativeFile,
}:
if pins == null then
  null
else
  builtins.foldl' (
    _: key:
    let
      parsed = parseInstKey key;
      nsName = parsed.ns;
      instName = parsed.inst;
      instCfg = mergedInstances.${nsName}.${instName} or null;
      where = if pins.file == null then "the pins attrset" else relativeFile pins.file;
    in
    if instCfg == null then
      fail {
        message = "kix.pins: ${where} pins instance '${key}', which cluster '${clusterName}' does not have. Instances in namespace '${nsName}': ${
          let
            names = builtins.attrNames (mergedInstances.${nsName} or { });
          in
          if names == [ ] then "none" else builtins.concatStringsSep ", " names
        }.";
        fix = "A pin file with instance pins belongs to one cluster. Give each cluster that applies instance pins its own file.";
      }
    else if packageLib.isImport instCfg.package then
      fail "kix.pins: ${where} pins instance '${key}', which is an import. An import renders no workloads, so it has no image to pin."
    else
      null
  ) null (builtins.attrNames pins.instances)
