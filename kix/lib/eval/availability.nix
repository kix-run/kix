# Enforce what an availability level means for an instance and a cluster.
# Packages receive the level as an argument and map it onto replica counts,
# so the level, its ceilings, and these checks belong to the core. The
# availability plugin only derives topology spread, the rollout strategy,
# and PodDisruptionBudgets.
#
# The checks of replicas per node or zone read each workload's final
# manifest, after `partsOverlays`, whoever wrote its placement.
# `core/availability.nix` `separationProblems` decides whether the placement
# keeps the replicas apart.
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail ownWarnings;
  inherit (import ../core/util.nix { inherit lib; }) reasonSentence;
  inherit (import ../core/workload-kinds.nix { inherit lib; }) spreadKinds;
  avail = import ../core/availability.nix { inherit lib; };

  # Return the resolved availability of resource `r`: the workload's own,
  # capped one when a workload builder sealed it, or else the instance's.
  availabilityOf = instanceAvailability: r: r._build.availability or instanceAvailability;

  replicasOf =
    r:
    let
      m = r.rawManifest or { };
    in
    if builtins.elem (m.kind or "") spreadKinds && builtins.isInt (m.spec.replicas or null) then
      m.spec.replicas
    else
      null;
in
{
  inherit availabilityOf;

  # Return `{ guard, warnings }` for a managed instance. `guard` fails when
  # the cluster's capabilities cannot offer the instance's level, when a
  # workload runs more than one replica under a `none` ceiling, when an
  # instance's `replicasPerDomain` or `surge` entry names no workload, when
  # a `replicasPerDomain.count` reaches the replica count, when a workload's
  # placement lets its replicas share a node or zone, when an autoscaler
  # scales a workload whose fixed count gets no limit, when the zones cannot
  # hold every replica, or when a limited Deployment can surge without a
  # reason. Each check reads the workload after `partsOverlays`. `warnings`
  # holds the instance's resolution warnings and a warning for each workload
  # in the root closure that runs one replica at node or zone level.
  instanceChecks =
    {
      # The instance's resolved availability (`core/availability.nix`
      # `resolve`).
      availability,
      namespaceName,
      instanceName,
      allPartResources,
      forwardReachable,
      # The label that names a node's zone (`cluster.topology.zoneKey`).
      zoneKey ? null,
      # `cluster.capabilities.availabilityZones`, or null when unknown.
      zones ? null,
      # The cluster's `cluster.topology`, or null in tests that check no
      # placement.
      topology ? null,
    }:
    let
      levelOf = r: (availabilityOf availability r).level;
      instance = "${namespaceName}/${instanceName}";
      entries = availability.objectEntries or { };
      replicasPerDomainEntries = entries.replicasPerDomain or { };
      surgeEntries = entries.surge or { };

      workloads = builtins.filter (
        r: builtins.elem (r.rawManifest.kind or "") spreadKinds
      ) allPartResources;
      keyOf = r: avail.objectKey r.rawManifest.kind r.rawManifest.metadata.name;
      objectOf = r: {
        inherit (r.rawManifest) kind;
        name = builtins.unsafeDiscardStringContext r.rawManifest.metadata.name;
      };
      constraintsOf = r: r.rawManifest.spec.template.spec.topologySpreadConstraints or [ ];
      isLimited = r: builtins.any avail.isDomainLimit (constraintsOf r);
      # A workload at `node` or `zone` whose replicas must stay apart: more
      # than one replica, or a count left to an autoscaler.
      needsLimit =
        r:
        let
          replicas = r.rawManifest.spec.replicas or null;
        in
        avail.atLeast "node" (levelOf r)
        && (if builtins.isInt replicas then replicas > 1 else replicas == null);

      # An instance entry that names no workload of the instance. Reading
      # every entry also checks its form, including an entry no check uses.
      strayEntry =
        option: kinds:
        let
          keys = map keyOf (builtins.filter (r: builtins.elem r.rawManifest.kind kinds) workloads);
          options = lib.concatMapStringsSep ", " (k: "\"${k}\"") keys;
        in
        lib.mapAttrsToList
          (key: _: {
            inherit instance;
            id = "K7981";
            message = "instances.${namespaceName}.${instanceName}.${option} sets \"${key}\", which does not match any ${lib.concatStringsSep " or " kinds} in this instance. Kix stopped evaluation.";
            fix =
              if keys == [ ] then
                "Remove \"${key}\" from instances.${namespaceName}.${instanceName}.${option}; this instance has no ${lib.concatStringsSep " or " kinds} workloads."
              else
                "Change \"${key}\" to one of this instance's workloads (${options}) in `<Kind>/<name>` format, or remove the entry.";
          })
          (
            lib.filterAttrs (key: _: !(builtins.elem key keys)) (
              if option == "surge" then surgeEntries else replicasPerDomainEntries
            )
          );
      strayEntries =
        strayEntry "replicasPerDomain" [
          "Deployment"
          "StatefulSet"
        ]
        ++ strayEntry "surge" [ "Deployment" ];

      # A `replicasPerDomain.count` at or above the replica count puts no
      # limit on the workload.
      countAtReplicas = builtins.filter (
        r:
        let
          replicas = replicasOf r;
          perDomain = r._build.replicasPerDomain or null;
        in
        replicas != null
        && perDomain != null
        && perDomain.count >= replicas
        && avail.atLeast "node" (levelOf r)
      ) workloads;
      countAtReplicasMessage =
        r:
        let
          m = r.rawManifest;
          count = r._build.replicasPerDomain.count;
          domain = if levelOf r == "zone" then "zone" else "node";
        in
        {
          inherit instance;
          id = "K9194";
          object = objectOf r;
          message =
            "${m.kind} '${m.metadata.name}' sets replicasPerDomain.count = ${toString count} with ${toString m.spec.replicas} replicas at availability \"${levelOf r}\", "
            + "which would allow all ${toString m.spec.replicas} replicas on a single ${domain}. Kix stopped evaluation.";
          fix =
            "Set replicasPerDomain.count below ${toString m.spec.replicas}. If all replicas can run in one ${domain}, "
            + "remove replicasPerDomain and set `instances.${namespaceName}.${instanceName}.availability = \"${
              if levelOf r == "zone" then "node" else "pod"
            }\";`.";
        };

      separationOf =
        r:
        avail.separationProblems {
          level = levelOf r;
          podSpec = r.rawManifest.spec.template.spec or { };
          podLabels = r.rawManifest.spec.template.metadata.labels or { };
          namespace = r.rawManifest.metadata.namespace or namespaceName;
          inherit topology;
          replicasPerDomain = r._build.replicasPerDomain or null;
          surge = if r.rawManifest.kind == "Deployment" then r._build.surge or null else null;
        };
      unseparated = lib.optionals (topology != null) (
        builtins.filter (r: needsLimit r && separationOf r != [ ]) workloads
      );
      unseparatedMessage =
        r:
        let
          m = r.rawManifest;
          level = levelOf r;
          domain = if level == "zone" then "zone" else "node";
        in
        {
          inherit instance;
          id = "K3077";
          object = objectOf r;
          message =
            "${m.kind} '${m.metadata.name}' runs at availability \"${level}\", so its replicas must stay on separate ${domain}s, but its placement lets them share a ${domain}. "
            + lib.concatStringsSep " " (separationOf r)
            + " Kix stopped evaluation.";
          fix =
            "Remove its own `topologySpreadConstraints` so Kix derives one replica per ${domain}, or build them with `kix.availability.spreadConstraints`. "
            + "If its replicas may share a ${domain}, set "
            + "`instances.${namespaceName}.${instanceName}.replicasPerDomain.\"${keyOf r}\" = { count = <n>; reason = \"...\"; };` "
            + "(or `replicasPerDomain` on the workload builder) and limit it to that count. "
            + "If it does not need to survive the loss of a ${domain}, set `instances.${namespaceName}.${instanceName}.availability = \"${
              if level == "zone" then "node" else "pod"
            }\";`.";
        };

      # An autoscaler that scales a workload whose fixed count of fewer
      # than two replicas gets it no limit, so the replicas it adds can
      # share a node.
      scalers = builtins.filter (
        r:
        let
          m = r.rawManifest or { };
        in
        (m.kind or null) == "HorizontalPodAutoscaler"
        || ((m.kind or null) == "ScaledObject" && lib.hasPrefix "keda.sh/" (m.apiVersion or ""))
      ) allPartResources;
      scalerOf =
        r:
        lib.findFirst (
          s:
          let
            ref = s.rawManifest.spec.scaleTargetRef or { };
          in
          (ref.kind or "Deployment") == r.rawManifest.kind
          &&
            builtins.unsafeDiscardStringContext (ref.name or "")
            == builtins.unsafeDiscardStringContext r.rawManifest.metadata.name
        ) null scalers;
      fixedAndScaled = builtins.filter (
        r:
        let
          replicas = replicasOf r;
        in
        replicas != null && replicas < 2 && avail.atLeast "node" (levelOf r) && scalerOf r != null
      ) workloads;
      fixedAndScaledMessage =
        r:
        let
          m = r.rawManifest;
          scaler = (scalerOf r).rawManifest;
          domain = if levelOf r == "zone" then "zone" else "node";
        in
        {
          inherit instance;
          id = "K4298";
          object = objectOf r;
          message =
            "${m.kind} '${m.metadata.name}' sets spec.replicas = ${toString m.spec.replicas}, but ${scaler.kind} '${scaler.metadata.name}' scales it. "
            + "At availability \"${levelOf r}\" Kix keeps replicas on separate ${domain}s only for a workload with 2 or more replicas, or with spec.replicas unset, "
            + "so the replicas the autoscaler adds could share a ${domain}. Kix stopped evaluation.";
          fix = "Leave spec.replicas unset so the autoscaler sets the count, or set it to 2 or more.";
        };

      # Zones that cannot hold every replica under the per-zone limit, so
      # some replicas would wait Pending for good.
      zoneCount = if builtins.isList zones then builtins.length zones else null;
      zoneLimitOf =
        r:
        lib.findFirst (c: avail.isDomainLimit c && (c.topologyKey or null) == zoneKey) null (
          constraintsOf r
        );
      overZones = builtins.filter (
        r:
        let
          replicas = replicasOf r;
          limit = zoneLimitOf r;
        in
        zoneCount != null && replicas != null && limit != null && replicas > zoneCount * limit.maxSkew
      ) workloads;
      overZonesMessage =
        r:
        let
          m = r.rawManifest;
          perZone = (zoneLimitOf r).maxSkew;
          needed = (m.spec.replicas + zoneCount - 1) / zoneCount;
          waiting = m.spec.replicas - zoneCount * perZone;
        in
        {
          inherit instance;
          id = "K1040";
          object = objectOf r;
          message =
            "${m.kind} '${m.metadata.name}' requests ${toString m.spec.replicas} replicas, "
            + "but availability \"zone\" allows at most ${toString perZone} per zone across the ${toString zoneCount} "
            + "declared ${
              if zoneCount == 1 then "zone" else "zones"
            } (cluster.capabilities.availabilityZones), "
            + "leaving ${toString waiting} ${
              if waiting == 1 then "replica" else "replicas"
            } permanently Pending. Kix stopped evaluation.";
          fix =
            "Lower replicas to ${toString (zoneCount * perZone)} or fewer, set "
            + "`instances.${namespaceName}.${instanceName}.replicasPerDomain.\"${keyOf r}\" = { count = ${toString needed}; reason = \"...\"; };` "
            + "(or pass `replicasPerDomain` to the workload builder), "
            + "or set `instances.${namespaceName}.${instanceName}.availability = \"node\";`.";
        };

      # A Deployment whose replicas are limited per node or zone and whose
      # strategy can start pods above the replica count. A surge can put
      # an old and a new pod of the Deployment on one node.
      surges = builtins.filter (
        r:
        r.rawManifest.kind == "Deployment"
        && (needsLimit r || isLimited r)
        && avail.strategyCanSurge (r.rawManifest.spec.strategy or { })
        && (r._build.surge or null) == null
      ) workloads;
      surgeMessage =
        r:
        let
          m = r.rawManifest;
          domain =
            if
              levelOf r == "zone"
              || builtins.any (c: avail.isDomainLimit c && (c.topologyKey or null) == zoneKey) (constraintsOf r)
            then
              "zone"
            else
              "node";
        in
        {
          inherit instance;
          id = "K1335";
          object = objectOf r;
          message =
            "Deployment '${m.metadata.name}' limits replicas per ${domain}, but its spec.strategy allows surge pods "
            + "during a rollout (maxSurge is unset or greater than 0). Extra rollout pods would either stay Pending or share a ${domain} with running pods. Kix stopped evaluation.";
          fix =
            "Set `spec.strategy.rollingUpdate.maxSurge = 0` or `spec.strategy.type = \"Recreate\"` (or omit `spec.strategy` when Kix derives spread, so Kix sets `maxSurge = 0` and `maxUnavailable = 1`). "
            + "If this Deployment must start new pods before stopping old ones, set "
            + "`instances.${namespaceName}.${instanceName}.surge.\"${keyOf r}\" = { reason = \"...\"; };` "
            + "(or pass `surge = { reason = \"...\"; }` to the workload builder).";
        };

      shortfall = builtins.filter (
        r:
        let
          replicas = replicasOf r;
        in
        replicas != null && replicas < 2 && avail.atLeast "node" (levelOf r) && forwardReachable r
      ) allPartResources;
      shortfallWarnings = map (r: {
        rule = "library.singleReplica";
        message =
          "${r.rawManifest.kind} '${r.rawManifest.metadata.name}' runs "
          + "${toString r.rawManifest.spec.replicas} replica under availability \"${levelOf r}\": "
          + "losing its node would cause downtime. Map the replica count with kix.availability.pick, "
          + "or, if the workload cannot run more than one pod, set availability.max = \"none\" "
          + "on its builder call.";
      }) shortfall;

      ceilingOf =
        r:
        let
          a = availabilityOf availability r;
        in
        if (a.ceiling or null) == null then
          null
        else
          {
            level = a.ceiling;
            from = a.ceilingFrom or "package";
            reason = a.ceilingReason or null;
          };
      overReplicated = builtins.filter (
        r:
        let
          replicas = replicasOf r;
        in
        replicas != null && replicas > 1 && ((ceilingOf r).level or null) == "none"
      ) allPartResources;
      ceilingSource = {
        builder = "availability.max on its builder call";
        package = "the package's meta.availability.max";
      };
      overReplicatedMessage =
        r:
        let
          m = r.rawManifest;
          ceiling = ceilingOf r;
        in
        {
          instance = "${namespaceName}/${instanceName}";
          message =
            "${m.kind} '${m.metadata.name}' runs "
            + "${toString m.spec.replicas} replicas, but ${ceilingSource.${ceiling.from}} is \"none\", "
            + "so it supports one pod at a time."
            + lib.optionalString (ceiling.reason != null) " ${reasonSentence ceiling.reason}";
          fix =
            "Set its replica count to 1. If you maintain the package "
            + "and the program can coordinate several replicas (leader election, an HA mode, a shared "
            + "work queue), remove or raise the ceiling, or compute it from config on the builder call, "
            + "and map the count with kix.availability.pick.";
        };
    in
    {
      guard =
        let
          problems =
            lib.optional (availability.substrateProblem != null) availability.substrateProblem
            ++ map overReplicatedMessage overReplicated
            ++ strayEntries
            ++ map countAtReplicasMessage countAtReplicas
            ++ map unseparatedMessage unseparated
            ++ map fixedAndScaledMessage fixedAndScaled
            ++ map overZonesMessage overZones
            ++ map surgeMessage surges;
        in
        # Check the form of every instance entry first: a malformed entry
        # fails on its own.
        builtins.deepSeq entries (if problems == [ ] then null else fail problems);
      warnings = ownWarnings (availability.warnings ++ shortfallWarnings);
    };

  # Return the cluster's warnings about capabilities that decide its
  # availability substrate and that the cluster leaves unset.
  clusterWarnings =
    cluster:
    let
      multiNode = cluster.capabilities.multiNode or null;
      zones = cluster.capabilities.availabilityZones or null;
    in
    ownWarnings (
      lib.optional (multiNode == null) {
        rule = "library.capabilityUnset";
        clusterOption = "cluster.capabilities.multiNode";
        message =
          "cluster.capabilities.multiNode is not set. Kix assumes \"${cluster.availability.substrate}\" availability "
          + "and cannot verify whether the cluster has multiple nodes for required pod spread rules.";
        fix = "Set cluster.capabilities.multiNode to true or false in the cluster definition.";
      }
      ++ lib.optional (multiNode == true && zones == null) {
        rule = "library.capabilityUnset";
        clusterOption = "cluster.capabilities.availabilityZones";
        message =
          "cluster.capabilities.availabilityZones is not set. Kix assumes \"node\" availability "
          + "and spreads pods across nodes (${cluster.topology.hostKey}) without spreading across zones.";
        fix = "Set cluster.capabilities.availabilityZones to your zone names in the cluster definition, or to [ ] for a single zone.";
      }
    );
}
