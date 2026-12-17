# Availability levels (`none`, `pod`, `node`, and `zone`) and helpers exposed
# to packages as `kix.availability`.
#
#   none  downtime on any failure or update is accepted
#   pod   a pod crash or a rolling update causes no downtime
#   node  the loss of one node causes no downtime      (needs multiNode)
#   zone  the loss of one zone causes no downtime      (needs two or more zones)
#
# The same levels serve as ceilings via `meta.availability.max` on a package
# or `availability.max` on a workload builder call. A `none` ceiling restricts
# a Deployment or StatefulSet to at most one replica.
{ lib }:

let
  inherit (import ./error.nix { inherit lib; }) fail failFor;
  inherit (import ./util.nix { inherit lib; }) reasonSentence;
  levels = [
    "none"
    "pod"
    "node"
    "zone"
  ];

  rank =
    level:
    let
      i = lib.lists.findFirstIndex (l: l == level) null levels;
    in
    if i == null then
      fail "availability: '${toString level}' is not one of ${lib.concatStringsSep ", " levels}"
    else
      i;

  # Validate that `value` is a known availability level, or fail with an error
  # about `what`. The error goes through `fail`, which by default names the
  # instance `where`. A caller that holds a scope passes the scope's `fail`.
  checkCeiling =
    {
      value,
      what,
      where ? null,
      fail ? failFor { instance = where; },
    }:
    let
      shown = if builtins.isString value then "\"${value}\"" else "a ${builtins.typeOf value}";
    in
    if builtins.isString value && builtins.elem value levels then
      value
    else
      fail {
        message = "${what} = ${shown} is not an availability level.";
        fix = "Use one of ${lib.concatMapStringsSep ", " (l: "\"${l}\"") levels}.";
      };

  # Return true when `level` is at least `min`.
  atLeast = min: level: rank level >= rank min;

  # Select the entry for `level` from `table`, requiring every availability
  # level to be present.
  pick = level: table: builtins.seq (checkPickTable table) table.${level};

  checkPickTable =
    table:
    let
      missing = builtins.filter (l: !(table ? ${l})) levels;
    in
    missing == [ ]
    || fail {
      message = "kix.availability.pick: table is missing ${lib.concatStringsSep ", " missing}.";
      fix = "Give an entry for every level: ${lib.concatStringsSep ", " levels}.";
    };

  # Extract `max` from a package's `meta.availability` attrset, or return null.
  # The attrset may also set `reason`, a sentence that says why the package
  # cannot run above `max` (`ceilingReasonOfMeta`).
  ceilingOfMeta =
    { value, where }:
    let
      unknown = builtins.attrNames (
        removeAttrs value [
          "max"
          "reason"
        ]
      );
    in
    if value == null then
      null
    else if !builtins.isAttrs value then
      fail {
        instance = where;
        message = "meta.availability is a ${builtins.typeOf value}.";
        fix = "Write meta.availability.max = \"<level>\".";
      }
    else if unknown != [ ] then
      fail {
        instance = where;
        message = "meta.availability has unknown attribute(s): ${lib.concatStringsSep ", " unknown}.";
        fix = "Use only `max` and `reason` in meta.availability.";
      }
    else if !builtins.isString (value.reason or "") then
      fail {
        instance = where;
        message = "meta.availability.reason must be a string, got ${builtins.typeOf value.reason}.";
        fix = "Set meta.availability.reason to a sentence explaining why the package cannot run at a higher level, for example `meta.availability.reason = \"Only one pod can write to the SQLite database at a time.\";`.";
      }
    else
      value.max or null;

  # Return `reason` from a package's `meta.availability` attrset, or null.
  # `ceilingOfMeta` checks its type.
  ceilingReasonOfMeta = value: if builtins.isAttrs value then value.reason or null else null;

  # Return `{ pick, atLeast }` scoped to `ceiling` (`meta.availability.max`).
  # Fail when a package tests `atLeast` for a level above its own ceiling.
  underCeiling =
    { ceiling, where }:
    if ceiling == null then
      { inherit pick atLeast; }
    else
      {
        inherit pick;
        atLeast =
          min: level:
          if rank min > rank ceiling then
            fail {
              instance = where;
              message = "kix.availability.atLeast \"${min}\": meta.availability.max is \"${ceiling}\", so this test is always false.";
              fix = "Put the ceiling on the builder calls of the workloads that cannot reach \"${min}\", or remove the test.";
            }
          else
            atLeast min level;
      };

  # Return `{ level, certain }` for the highest availability level supported by
  # `capabilities`. `certain` is false when the deciding capabilities are null.
  substrate =
    capabilities:
    let
      multiNode = capabilities.multiNode or null;
      zones = capabilities.availabilityZones or null;
    in
    if multiNode == false then
      {
        level = "none";
        certain = true;
      }
    else if zones != null && builtins.length zones > 1 then
      {
        level = "zone";
        certain = multiNode != null;
      }
    else
      {
        level = "node";
        certain = multiNode != null && zones != null;
      };

  # Return the topology keys to spread pods across, outermost first. A
  # confirmed single-node cluster has none. A multi-zone cluster spreads by
  # zone and host, and any other cluster by host.
  failureDomainKeys =
    {
      capabilities,
      zoneKey,
      hostKey,
    }:
    let
      zones = capabilities.availabilityZones or null;
    in
    if (capabilities.multiNode or null) == false then
      [ ]
    else if zones != null && builtins.length zones > 1 then
      [
        zoneKey
        hostKey
      ]
    else
      [ hostKey ];

  # Build `topologySpreadConstraints` for pods at `level` selected by
  # `selector` (`matchLabels`). Returns one constraint per failure-domain key
  # in `topology`, or `[ ]` on a single-node cluster. Packages use this for
  # operator-managed operands whose CRs accept pod topology spread constraints.
  spreadConstraints =
    {
      level,
      selector,
      topology,
    }:
    let
      whenUnsatisfiable =
        key:
        if level == "zone" && key == topology.zoneKey then
          "DoNotSchedule"
        else if level == "node" && key == topology.hostKey then
          "DoNotSchedule"
        else
          "ScheduleAnyway";
    in
    # `nodeTaintsPolicy = "Honor"` excludes tainted control-plane nodes from
    # skew counts so a hard hostname constraint does not block worker pods.
    map (key: {
      topologyKey = key;
      maxSkew = 1;
      whenUnsatisfiable = whenUnsatisfiable key;
      nodeTaintsPolicy = "Honor";
      labelSelector.matchLabels = selector;
    }) topology.failureDomainKeys;

  # Resolve an instance's effective availability level from `instanceOverride`
  # or `clusterDefault`, and cap it at `ceiling` (`meta.availability.max`).
  # `substrateProblem` is the error for a level the cluster's capabilities
  # cannot offer, or null. Resolving does not raise it, because an inactive
  # optional instance deploys nothing. `eval/availability.nix` raises it for
  # each instance Kix deploys.
  resolve =
    {
      capabilities,
      clusterDefault,
      instanceOverride ? null,
      ceiling ? null,
      # Why the package cannot run above `ceiling`, or null.
      ceilingReason ? null,
      where,
    }:
    let
      packageCeiling =
        if ceiling == null then
          null
        else
          checkCeiling {
            value = ceiling;
            inherit where;
            what = "meta.availability.max";
          };
      sub = substrate capabilities;
      requested = if instanceOverride != null then instanceOverride else clusterDefault;
      requestedFrom =
        if instanceOverride != null then
          "instances.${builtins.replaceStrings [ "/" ] [ "." ] where}.availability"
        else
          "cluster.availability.default";
      overSubstrate = rank requested > rank sub.level;
      capped = packageCeiling != null && rank requested > rank packageCeiling;
      level = if capped then packageCeiling else requested;
      needs =
        if requested == "zone" then
          "two or more cluster.capabilities.availabilityZones"
        else
          "cluster.capabilities.multiNode = true";
    in
    {
      inherit
        level
        requested
        capped
        ;
      substrateProblem =
        if overSubstrate && sub.certain then
          {
            instance = where;
            message = "${requestedFrom} is \"${requested}\", which requires ${needs}, but this cluster's capabilities support at most \"${sub.level}\". Kix stopped the build.";
            fix =
              "Lower ${requestedFrom} to \"${sub.level}\" (or lower)."
              + "\nIf this cluster has the required nodes or zones, declare ${needs} in your cluster definition.";
          }
        else
          null;
      ceiling = packageCeiling;
      ceilingReason = if packageCeiling == null then null else ceilingReason;
      substrate = sub;
      warnings =
        lib.optional (overSubstrate && !sub.certain) {
          rule = "library.availabilityUnverified";
          message =
            "${requestedFrom} = \"${requested}\" needs ${needs}, which this cluster has not declared. "
            + "Set the capability to match your environment, or lower the availability level. Kix cannot verify the requested availability without this information.";
        }
        ++ lib.optional capped {
          rule = "library.availabilityCapped";
          message =
            "availability \"${requested}\" was requested but the package declares "
            + "meta.availability.max = \"${packageCeiling}\", so it runs at \"${packageCeiling}\". "
            + lib.optionalString (ceilingReason != null) "${reasonSentence ceilingReason} "
            + "This instance does not meet the requested availability level.";
        };
    };
in
{
  inherit
    levels
    rank
    checkCeiling
    ceilingOfMeta
    ceilingReasonOfMeta
    underCeiling
    atLeast
    pick
    substrate
    failureDomainKeys
    spreadConstraints
    resolve
    ;
}
