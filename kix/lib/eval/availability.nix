# Enforce what an availability level means for an instance and a cluster.
# Packages receive the level as an argument and map it onto replica counts,
# so the level, its ceilings, and these checks belong to the core. The
# availability plugin only derives topology spread, the rollout strategy,
# and PodDisruptionBudgets.
#
# The checks of replicas per node or zone read each workload's final
# manifest, after `partsOverlays`. A limit is there when the pod template
# holds a constraint that `core/availability.nix` `isDomainLimit` accepts,
# whoever wrote it.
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
  # a `replicasPerDomain.count` reaches the replica count, when the zones
  # cannot hold every replica, or when a limited Deployment can surge
  # without a reason. Each check reads the workload after `partsOverlays`. `warnings` holds the instance's
  # resolution warnings and a warning for each workload in the root closure
  # that runs one replica at node or zone level.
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
            message = "instances.${namespaceName}.${instanceName}.${option} has an entry \"${key}\", but the instance builds no ${lib.concatStringsSep " or " kinds} of that name.";
            fix =
              if keys == [ ] then
                "Remove the entry."
              else
                "Use the key of one of its workloads (${options}), written `<Kind>/<name>`, or remove the entry.";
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
            "${m.kind} '${m.metadata.name}' sets replicasPerDomain.count = ${toString count}, and it runs "
            + "${toString m.spec.replicas} replicas, so every replica could share one ${domain}. "
            + "That gives no more than availability \"pod\".";
          fix =
            "Lower replicasPerDomain.count below ${toString m.spec.replicas}. If every replica may share one ${domain}, "
            + "remove replicasPerDomain and set `instances.${namespaceName}.${instanceName}.availability = \"pod\";`.";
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
            "${m.kind} '${m.metadata.name}' runs ${toString m.spec.replicas} replicas at availability \"zone\", "
            + "which allows ${toString perZone} per zone, but the cluster has ${toString zoneCount} zones "
            + "(cluster.capabilities.availabilityZones). ${toString waiting} "
            + "${if waiting == 1 then "replica" else "replicas"} would wait Pending.";
          fix =
            "Lower its replica count to ${toString (zoneCount * perZone)}, or let each zone hold more replicas with "
            + "`replicasPerDomain = { count = ${toString needed}; reason = \"...\"; }` on its builder call or "
            + "`instances.${namespaceName}.${instanceName}.replicasPerDomain.\"${keyOf r}\"`, "
            + "or set `instances.${namespaceName}.${instanceName}.availability = \"node\";`.";
        };

      # A Deployment whose replicas are limited per node or zone and whose
      # strategy can start pods above the replica count. A surge can put
      # an old and a new pod of the Deployment on one node.
      surges = builtins.filter (
        r:
        r.rawManifest.kind == "Deployment"
        && isLimited r
        && avail.strategyCanSurge (r.rawManifest.spec.strategy or { })
        && (r._build.surge or null) == null
      ) workloads;
      surgeMessage =
        r:
        let
          m = r.rawManifest;
        in
        {
          inherit instance;
          id = "K1335";
          object = objectOf r;
          message =
            "Deployment '${m.metadata.name}' runs at availability \"${levelOf r}\", which limits its replicas per "
            + "${
              if levelOf r == "zone" then "zone" else "node"
            }, and its spec.strategy lets a rollout start pods "
            + "above the replica count (maxSurge is unset or above 0). A surge can put an old and a new pod on one node.";
          fix =
            "Remove spec.strategy, and Kix sets maxSurge = 0 and maxUnavailable = 1. Or set "
            + "spec.strategy.rollingUpdate.maxSurge = 0, or type = \"Recreate\". If the Deployment must surge, set "
            + "`surge = { reason = \"...\"; }` on its builder call or "
            + "`instances.${namespaceName}.${instanceName}.surge.\"${keyOf r}\" = { reason = \"...\"; };`.";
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
