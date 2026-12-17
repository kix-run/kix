# Handle the `instances` blocks that set no `package`. Such a block approves
# controls for an instance Kix adds automatically, and sets nothing else.
# `split` separates them from the instances the cluster declares, and
# `merge` applies their `approve` to the automatic instances, refusing a
# block that names no automatic instance or sets more than `approve`.
{ lib }:

let
  inherit (import ../../core/error.nix { inherit lib; }) fail;
  inherit (import ../helpers.nix { inherit lib; }) instKey;

  hasPackage = inst: inst.package != null;

  # Return true when an instance's `config` holds no definition but the
  # empty default. The option is a deferred module, so each definition
  # arrives wrapped in `imports`.
  configIsEmpty =
    c: builtins.all (i: builtins.all (m: m == { }) (i.imports or [ i ])) (c.imports or [ c ]);

  # The values an instance block holds when it sets only `approve`. A key
  # missing here counts as set, so a new instance option, including one a
  # plugin adds, must be listed with its default. The test
  # `approvals-approve-only-block` fails when one is missing.
  approveOnlyDefaults = {
    availability = null;
    replicasPerDomain = { };
    surge = { };
    platformIntents = { };
    aliases = null;
    deps = { };
    partsOverlays = [ ];
    version = null;
    labelStyle = "kix";
    selectorLabels = null;
    extraDeps = [ ];
    optional = false;
  };
in
{
  # Return `{ declared; approveOnly; }` for the cluster's `instances`:
  # the instances that set `package`, by namespace, and a list of the
  # blocks that do not.
  split = instances: {
    declared = lib.mapAttrs (_: lib.filterAttrs (_: hasPackage)) instances;
    approveOnly = lib.concatLists (
      lib.mapAttrsToList (
        ns: insts:
        lib.mapAttrsToList (instName: inst: {
          inherit ns instName;
          inherit (inst) approve;
          extra =
            lib.filterAttrs (k: v: !(approveOnlyDefaults ? ${k}) || v != approveOnlyDefaults.${k}) (
              removeAttrs inst [
                "package"
                "approve"
                "config"
              ]
            )
            // lib.optionalAttrs (!configIsEmpty inst.config) { inherit (inst) config; };
        }) (lib.filterAttrs (_: inst: !(hasPackage inst)) insts)
      ) instances
    );
  };

  # Return every instance by namespace: the automatic ones, overridden by
  # the declared ones, with each approve-only block's `approve` applied.
  merge =
    {
      autoInstances,
      declared,
      approveOnly,
    }:
    builtins.foldl' (
      acc: b:
      if !((autoInstances.${b.ns} or { }) ? ${b.instName}) then
        fail {
          instance = instKey b.ns b.instName;
          message = "`instances.${b.ns}.${b.instName}.package` is not set, and Kix did not add '${b.instName}' in namespace '${b.ns}' from `availablePackages`. Kix stopped evaluation.";
          fix = "Set `instances.${b.ns}.${b.instName}.package`, or remove this block. If you meant to set `approve` for an automatic instance, check its namespace and name.";
        }
      else if b.extra != { } then
        fail {
          instance = instKey b.ns b.instName;
          message = "`instances.${b.ns}.${b.instName}` sets ${
            lib.concatMapStringsSep ", " (k: "`${k}`") (builtins.attrNames b.extra)
          } without `package`. An instance block without `package` can set only `approve`. Kix stopped evaluation.";
          fix = "Set `instances.${b.ns}.${b.instName}.package` to configure this instance, or keep only `approve`.";
        }
      else
        lib.recursiveUpdate acc { ${b.ns}.${b.instName}.approve = b.approve; }
    ) (lib.recursiveUpdate autoInstances declared) approveOnly;
}
