# Compute the least use a pod or a custom resource makes of a namespace's
# ResourceQuota. Packages build a CRD's `usesAtLeast` with `helpers`, which
# packages see as `kix.usage`. The quota check in `buildCluster`
# (`eval/quota.nix`) reads the same functions.
#
# Usage is an attrset keyed by the same names a ResourceQuota's `spec.hard`
# uses: `pods`, `requests.cpu`, `limits.memory`, `requests.storage`,
# `persistentvolumeclaims`, `services`, `count/<resource>.<group>`, and so on.
# Values are integers: millicores for CPU, and base units (bytes or counts)
# for everything else. A key that is missing counts as zero. A declared usage
# may give values as quantity strings (`"20Gi"`, `"500m"`).
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  inherit (import ../core/util.nix { inherit lib; }) listOr;
  quantity = import ./quantity.nix { inherit lib; };

  isCpu = name: name == "cpu" || lib.hasSuffix ".cpu" name;

  # Parse a Kubernetes quantity into an integer, or return null if unparseable.
  parse =
    name: q:
    let
      parsed = builtins.tryEval (quantity.parse (if isCpu name then "cpu" else "memory") q);
    in
    if parsed.success then parsed.value else null;

  # Convert a container's `resources` attrset into quota usage metrics.
  # Kubernetes defaults an omitted request to the resource's limit.
  ofResources =
    resources:
    let
      limits = resources.limits or { };
      requests = limits // (resources.requests or { });
      prefixed =
        prefix: values:
        lib.filterAttrs (_: v: v != null) (
          lib.mapAttrs' (name: v: lib.nameValuePair "${prefix}.${name}" (parse name v)) values
        );
    in
    prefixed "requests" requests // prefixed "limits" limits;

  sum = lib.foldl' (
    acc: u:
    lib.zipAttrsWith (_: builtins.foldl' builtins.add 0) [
      acc
      u
    ]
  ) { };

  # Sum the resource usage of a single pod's regular containers. Init
  # containers are omitted so this lower bound never exceeds what Kubernetes
  # charges (the greater of the regular container sum and the largest init
  # container).
  ofPodSpec =
    spec:
    sum (map (c: ofResources (c.resources or { })) (listOr (spec.containers or [ ]))) // { pods = 1; };

  # Turn a declared usage into integers: parse quantity strings, and drop
  # keys whose value is null (unknown, so counted as zero).
  normalize =
    use:
    lib.mapAttrs (
      key: v:
      if builtins.isInt v then
        v
      else
        let
          parsed = parse key v;
        in
        if parsed == null then
          fail {
            message = "Quota usage `${key} = ${builtins.toJSON v}` is not a valid Kubernetes quantity, so Kix stopped evaluation.";
            fix = "Set `${key}` to an integer or a Kubernetes quantity string (such as `\"500m\"` or `\"20Gi\"`).";
          }
        else
          parsed
    ) (lib.filterAttrs (_: v: v != null) use);

  # Multiply every value of a usage by `n`.
  times = n: use: lib.mapAttrs (_: v: v * n) (normalize use);
in
{
  inherit
    isCpu
    parse
    normalize
    ofPodSpec
    sum
    times
    ;

  # Helpers for a CRD's `usesAtLeast`, exposed to packages as `kix.usage`.
  helpers = {
    # One pod's usage from its regular containers (a list of containers, or
    # a pod spec with `containers`). Applies Kubernetes' rule that a
    # container's missing request counts as its limit, and sets `pods = 1`.
    ofPod =
      containersOrSpec:
      ofPodSpec (
        if builtins.isList containersOrSpec then { containers = containersOrSpec; } else containersOrSpec
      );
    # Multiply a usage by a number of pods or copies.
    inherit times;
    # Add a list of usages together.
    add = uses: sum (map normalize uses);
  };
}
