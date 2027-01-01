# Check the `selectors` option of an instance, which sets the selector of
# single workloads. `scope/builders.nix` applies the entries.
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  workloadKinds = (import ../core/workload-kinds.nix { inherit lib; }).kinds;
  inherit (import ../core/availability.nix { inherit lib; }) objectKey;
  helpers = import ./helpers.nix { inherit lib; };

  # The kinds whose selector Kubernetes requires and never changes.
  kinds = builtins.filter (k: workloadKinds.${k}.selectorRequired or false) (
    builtins.attrNames workloadKinds
  );
in
{
  # Return null, or fail when an entry of `entries` names no workload of the
  # instance, is empty, or names a workload that a Helm chart rendered,
  # which keeps the chart's selector.
  guard =
    {
      namespaceName,
      instanceName,
      # The instance's `selectors`.
      entries,
      # The resources the instance deploys.
      resources,
    }:
    let
      instance = helpers.instKey namespaceName instanceName;
      path = key: "instances.${namespaceName}.${instanceName}.selectors.\"${key}\"";
      workloads = builtins.listToAttrs (
        map (r: {
          name = objectKey r.rawManifest.kind r.rawManifest.metadata.name;
          value = r;
        }) (builtins.filter (r: builtins.elem (r.rawManifest.kind or null) kinds) resources)
      );
      named = builtins.filter (key: workloads ? ${key}) (builtins.attrNames entries);
      problems =
        helpers.strayEntries {
          inherit
            namespaceName
            instanceName
            kinds
            entries
            ;
          option = "selectors";
          keys = builtins.attrNames workloads;
        }
        ++ map (key: {
          inherit instance;
          message = "${path key} is empty. Kubernetes refuses a workload without selector labels.";
          fix = "Set it to the `spec.selector.matchLabels` of the live workload, or remove the entry.";
        }) (builtins.filter (key: entries.${key} == { }) named)
        ++ map (key: {
          inherit instance;
          message = "${path key} names a workload from a Helm chart, which keeps the selector the chart gives it.";
          fix = "Remove the entry. To change the selector, use the chart's values or `patchResources` on `importChart`.";
        }) (builtins.filter (key: workloads.${key}._build.fromChart or false) named);
    in
    if entries == { } || problems == [ ] then null else fail problems;
}
