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
  inherit (import ../core/util.nix { inherit lib; }) reasonSentence listOr attrsOr;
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

  constraintsOf = r: r.rawManifest.spec.template.spec.topologySpreadConstraints or [ ];

  # Return the constraint that limits the replicas of `r` per zone, or null.
  zoneLimitOf =
    zoneKey: r:
    lib.findFirst (c: avail.isDomainLimit c && (c.topologyKey or null) == zoneKey) null (
      constraintsOf r
    );

  countOf = zones: if builtins.isList zones then builtins.length zones else null;
in
{
  inherit availabilityOf;

  # Return `{ guard, warnings }` for a managed instance. `guard` fails when
  # the cluster's capabilities cannot offer the instance's level, when a
  # workload runs more than one replica under a `none` ceiling, when an
  # instance's `replicasPerDomain` or `surge` entry names no workload, when
  # a `replicasPerDomain.count` reaches the replica count, when a workload's
  # placement lets its replicas share a node or zone, when a replica count
  # is not a whole number, when a ceiling below `node` without a reason
  # caps a set of several replicas, when the zones cannot hold every
  # replica, or when a limited Deployment can surge without a reason. Each check reads the workload after `partsOverlays`. `warnings`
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
            message = "instances.${namespaceName}.${instanceName}.${option} sets \"${key}\", which does not match any ${lib.concatStringsSep " or " kinds} in this instance.";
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
            + "which would allow all ${toString m.spec.replicas} replicas on a single ${domain}.";
          fix =
            "Set replicasPerDomain.count below ${toString m.spec.replicas}. If all replicas can share a single ${domain}, "
            + "remove replicasPerDomain and set `instances.${namespaceName}.${instanceName}.availability = \"${
              if levelOf r == "zone" then "node" else "pod"
            }\";`.";
        };

      separationOf =
        r:
        avail.separationProblems {
          level = levelOf r;
          podSpec = r.rawManifest.spec.template.spec or { };
          setLabels = r.rawManifest.spec.selector.matchLabels or { };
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
            "${m.kind} '${m.metadata.name}' runs at availability \"${level}\", which requires replicas to run on separate ${domain}s, but its pod placement allows replicas to share a ${domain}. "
            + lib.concatStringsSep " " (separationOf r);
          fix =
            "Remove custom `topologySpreadConstraints` and placement overrides so Kix derives 1 replica per ${domain}, or build spread constraints with `kix.availability.spreadConstraints`. "
            + "To allow multiple replicas per ${domain}, set "
            + "`instances.${namespaceName}.${instanceName}.replicasPerDomain.\"${keyOf r}\" = { count = <n>; reason = \"...\"; };` "
            + "(or `replicasPerDomain` on the workload builder) and enforce that limit. "
            + "If this workload does not need to survive the loss of a ${domain}, set `instances.${namespaceName}.${instanceName}.availability = \"${
              if level == "zone" then "node" else "pod"
            }\";`.";
        };

      # A ReplicaSet or ReplicationController gets no spread, budget, or
      # check from Kix, so at `node` and `zone` it may run one pod only.
      bareSets = builtins.filter (
        r:
        let
          m = r.rawManifest or { };
          replicas = (attrsOr (m.spec or null)).replicas or null;
        in
        builtins.elem (m.kind or null) [
          "ReplicaSet"
          "ReplicationController"
        ]
        && avail.atLeast "node" (levelOf r)
        && !(builtins.isInt replicas && replicas <= 1)
      ) allPartResources;
      bareSetMessage = r: {
        inherit instance;
        id = "K9137";
        object = objectOf r;
        message =
          "${r.rawManifest.kind} '${r.rawManifest.metadata.name}' can run multiple pods at availability \"${levelOf r}\", "
          + "but Kix derives spread constraints and disruption budgets only for Deployments and StatefulSets, so its pods could share a node or zone.";
        fix = "Replace it with a Deployment (`scope.mkDeployment`) or StatefulSet (`scope.mkStatefulSet`), or set `spec.replicas = 1`.";
      };

      # A replica count that is not a whole number. Kubernetes stores 3.0 as
      # 3, but every check here reads an integer, so it would skip them all.
      fractional = builtins.filter (
        r:
        let
          replicas = r.rawManifest.spec.replicas or null;
        in
        replicas != null && !builtins.isInt replicas
      ) workloads;
      fractionalMessage = r: {
        inherit instance;
        id = "K0523";
        object = objectOf r;
        message = "${r.rawManifest.kind} '${r.rawManifest.metadata.name}' sets spec.replicas = ${builtins.toJSON r.rawManifest.spec.replicas}, which is not an integer.";
        fix = "Set spec.replicas to an integer, such as 3.";
      };

      # A ceiling below the level the instance asked for takes a set of
      # several replicas out of the limit of one per node or zone, so it
      # must say why. A ceiling of `none` already refuses more than one
      # replica, and an autoscaler on it ([K7504]).
      unexplainedCeilings = builtins.filter (
        r:
        let
          a = availabilityOf availability r;
          replicas = r.rawManifest.spec.replicas or null;
          requested = a.requested or a.level;
        in
        (a.ceiling or null) != null
        && a.ceiling != "none"
        && !avail.isReason (a.ceilingReason or null)
        && avail.atLeast "node" requested
        && avail.rank a.level < avail.rank requested
        && (if builtins.isInt replicas then replicas > 1 else replicas == null)
      ) workloads;
      unexplainedCeilingMessage =
        r:
        let
          m = r.rawManifest;
          a = availabilityOf availability r;
          from = a.ceilingFrom or "package";
          set = {
            builder = "`availability = { max = \"${a.ceiling}\"; reason = \"...\"; }` on its builder call";
            package = "`meta.availability = { max = \"${a.ceiling}\"; reason = \"...\"; }` on the package";
          };
          domain = if a.level == "node" then "zone" else "node";
        in
        {
          inherit instance;
          id = "K6847";
          object = objectOf r;
          message =
            "${m.kind} '${m.metadata.name}' runs multiple replicas (or is autoscaled) when the instance requests availability \"${a.requested or a.level}\", "
            + "but its availability ceiling of \"${a.ceiling}\" omits `reason`, allowing replicas to share a ${domain} without explanation.";
          fix =
            "Add a non-empty `reason` explaining why replicas cannot be separated across ${domain}s (${set.${from}}), "
            + "or remove the ceiling if the workload supports \"${a.requested or a.level}\".";
        };

      # Zones that cannot hold every replica under the per-zone limit, so
      # some replicas would wait Pending for good.
      zoneCount = countOf zones;
      overZones = builtins.filter (
        r:
        let
          replicas = replicasOf r;
          limit = zoneLimitOf zoneKey r;
        in
        zoneCount != null && replicas != null && limit != null && replicas > zoneCount * limit.maxSkew
      ) workloads;
      overZonesMessage =
        r:
        let
          m = r.rawManifest;
          perZone = (zoneLimitOf zoneKey r).maxSkew;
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
            } permanently Pending.";
          fix =
            "Lower `spec.replicas` to ${toString (zoneCount * perZone)} or fewer, declare additional zones in `cluster.capabilities.availabilityZones`, set "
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
            + "during a rollout (maxSurge is unset or greater than 0). Extra rollout pods would either stay Pending or share a ${domain} with running pods.";
          fix =
            "Set `spec.strategy.rollingUpdate.maxSurge = 0` or `spec.strategy.type = \"Recreate\"`, or omit `spec.strategy` so Kix sets `maxSurge = 0` and `maxUnavailable = 1`. "
            + "If this Deployment must start new pods before stopping old ones, set "
            + "`instances.${namespaceName}.${instanceName}.surge.\"${keyOf r}\" = { reason = \"...\"; };` "
            + "(or pass `surge = { reason = \"...\"; }` to the workload builder).";
        };

      # A workload scaled to zero is switched off, so it has no downtime to
      # warn about.
      shortfall = builtins.filter (
        r: replicasOf r == 1 && avail.atLeast "node" (levelOf r) && forwardReachable r
      ) allPartResources;
      shortfallWarnings = map (r: {
        rule = "library.singleReplica";
        message =
          "${r.rawManifest.kind} '${r.rawManifest.metadata.name}' runs "
          + "1 replica under availability \"${levelOf r}\": "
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
            ++ map fractionalMessage fractional
            ++ map bareSetMessage bareSets
            ++ map unexplainedCeilingMessage unexplainedCeilings
            ++ map overZonesMessage overZones
            ++ map surgeMessage surges;
        in
        # Check the form of every instance entry first: a malformed entry
        # fails on its own.
        builtins.deepSeq entries (if problems == [ ] then null else fail problems);
      warnings = ownWarnings (availability.warnings ++ shortfallWarnings);
    };

  # Return the errors in how workloads and the objects around them in one
  # namespace keep replicas apart at `node` and `zone`, across instances:
  # an autoscaler that scales a workload whose fixed count of fewer than
  # two replicas gets it no limit ([K4298]), an autoscaler whose maximum the
  # zones cannot hold ([K3184]), and a set of several replicas that mounts one
  # PersistentVolumeClaim that several nodes cannot mount ([K3658]).
  # `resources` are every instance's sealed resources, and `ownerOf r` names
  # the instance that owns `r` as `<namespace>/<name>`. `zoneKey` and `zones`
  # are those of `instanceChecks`.
  clusterChecks =
    {
      resources,
      ownerOf,
      zoneKey ? null,
      zones ? null,
    }:
    let
      namespaceOf = r: builtins.unsafeDiscardStringContext (r.rawManifest.metadata.namespace or "");
      nameOf = v: builtins.unsafeDiscardStringContext (toString v);
      ofKind =
        kinds: builtins.filter (r: builtins.elem ((r.rawManifest or { }).kind or null) kinds) resources;
      levelOf = r: (r._build.availability or { }).level or null;
      limited = r: levelOf r != null && avail.atLeast "node" (levelOf r);
      objectOf = r: {
        inherit (r.rawManifest) kind;
        name = nameOf r.rawManifest.metadata.name;
      };
      sets = ofKind spreadKinds;
      workloads = builtins.filter limited sets;
      byNamespace = rs: builtins.groupBy namespaceOf rs;

      # Any object with `spec.scaleTargetRef` scales its target: a
      # HorizontalPodAutoscaler, a KEDA ScaledObject or HTTPScaledObject, and
      # others alike. One whose maximum is 1 adds no replica, so it is left
      # out. The maximum is `maxReplicas` (HorizontalPodAutoscaler),
      # `maxReplicaCount` (ScaledObject), or `replicas.max`
      # (HTTPScaledObject).
      maxOf =
        r:
        let
          spec = attrsOr (r.rawManifest.spec or null);
        in
        spec.maxReplicas or spec.maxReplicaCount or (attrsOr (spec.replicas or null)).max or null;
      scalers = byNamespace (
        builtins.filter (
          r:
          let
            spec = attrsOr ((attrsOr (r.rawManifest or null)).spec or null);
            max = maxOf r;
          in
          builtins.isAttrs (spec.scaleTargetRef or null) && !(builtins.isInt max && max <= 1)
        ) resources
      );
      scalerOf =
        r:
        lib.findFirst (
          s:
          let
            ref = attrsOr ((attrsOr (s.rawManifest.spec or null)).scaleTargetRef or null);
          in
          (ref.kind or "Deployment") == r.rawManifest.kind
          && nameOf (ref.name or "") == nameOf r.rawManifest.metadata.name
        ) null (scalers.${namespaceOf r} or [ ]);
      fixedAndScaled = builtins.filter (
        r:
        let
          replicas = replicasOf r;
        in
        replicas != null && replicas < 2 && scalerOf r != null
      ) workloads;
      fixedAndScaledMessage =
        r:
        let
          m = r.rawManifest;
          scaler = (scalerOf r).rawManifest;
          domain = if levelOf r == "zone" then "zone" else "node";
        in
        {
          instance = ownerOf r;
          id = "K4298";
          object = objectOf r;
          message =
            "${m.kind} '${m.metadata.name}' sets spec.replicas = ${toString m.spec.replicas} while targeted by ${scaler.kind} '${scaler.metadata.name}' in namespace '${namespaceOf r}'. "
            + "At availability \"${levelOf r}\", Kix derives per-${domain} spread constraints and a PodDisruptionBudget only when spec.replicas is unset or at least 2, "
            + "so replicas added by the autoscaler could share a ${domain}.";
          fix = "Leave `spec.replicas` unset so the autoscaler manages the replica count, or set `spec.replicas` to 2 or more.";
        };

      # An autoscaler whose maximum is more than the zones can hold under the
      # per-zone limit. The pods above the limit stay Pending, so the workload
      # is never ready, and a deploy that waits for it fails. KEDA scales up to
      # 100 replicas when an object sets no maximum.
      zoneCount = countOf zones;
      effectiveMaxOf =
        s:
        let
          max = maxOf s;
        in
        if
          max == null
          && builtins.elem s.rawManifest.kind [
            "ScaledObject"
            "HTTPScaledObject"
          ]
        then
          100
        else
          max;
      zoneCapacityOf = r: zoneCount * (zoneLimitOf zoneKey r).maxSkew;
      scaledOverZones = lib.optionals (zoneCount != null) (
        builtins.filter (
          r:
          let
            scaler = scalerOf r;
            max = effectiveMaxOf scaler;
          in
          zoneLimitOf zoneKey r != null && scaler != null && builtins.isInt max && max > zoneCapacityOf r
        ) workloads
      );
      scaledOverZonesMessage =
        r:
        let
          m = r.rawManifest;
          scaler = scalerOf r;
          max = effectiveMaxOf scaler;
          perZone = (zoneLimitOf zoneKey r).maxSkew;
          capacity = zoneCapacityOf r;
          options =
            {
              ScaledObject = {
                max = "spec.maxReplicaCount";
                min = "spec.minReplicaCount";
              };
              HTTPScaledObject = {
                max = "spec.replicas.max";
                min = "spec.replicas.min";
              };
            }
            .${scaler.rawManifest.kind} or {
              max = "spec.maxReplicas";
              min = "spec.minReplicas";
            };
          option = options.max;
          # A minimum above the capacity has to come down with the maximum,
          # because Kubernetes refuses a maximum below the minimum.
          min = lib.attrByPath (lib.splitString "." options.min) null scaler.rawManifest;
          lowered =
            if builtins.isInt min && min > capacity then "`${options.min}` and `${option}`" else "`${option}`";
          owner = ownerOf r;
          instancePath =
            if owner == null then
              "the instance's `"
            else
              "`instances.${lib.replaceStrings [ "/" ] [ "." ] owner}.";
        in
        {
          instance = owner;
          id = "K3184";
          object = objectOf r;
          message =
            "${scaler.rawManifest.kind} '${scaler.rawManifest.metadata.name}' can scale ${m.kind} '${m.metadata.name}' to ${toString max} replicas"
            + lib.optionalString (maxOf scaler == null) " (KEDA's default, because ${option} is unset)"
            + ", but availability \"zone\" allows at most ${toString perZone} per zone across the ${toString zoneCount} declared ${
              if zoneCount == 1 then "zone" else "zones"
            } (cluster.capabilities.availabilityZones), ${toString capacity} in total. "
            + "Replicas above ${toString capacity} would stay Pending, and later deploys would fail while waiting for them.";
          fix =
            "Set ${lowered} of ${scaler.rawManifest.kind} '${scaler.rawManifest.metadata.name}' to ${toString capacity} or fewer, "
            + "or set ${instancePath}availability = \"node\";` to allow several replicas per zone.";
        };

      # A ceiling of `none` runs one pod at a time, so nothing may scale it.
      noneScaled = builtins.filter (
        r: ((r._build.availability or { }).ceiling or null) == "none" && scalerOf r != null
      ) sets;
      noneScaledMessage =
        r:
        let
          m = r.rawManifest;
          scaler = (scalerOf r).rawManifest;
          reason = (r._build.availability or { }).ceilingReason or null;
        in
        {
          instance = ownerOf r;
          id = "K7504";
          object = objectOf r;
          message =
            "${m.kind} '${m.metadata.name}' has an availability ceiling of \"none\" (single pod only), but ${scaler.kind} '${scaler.metadata.name}' in namespace '${namespaceOf r}' scales it above 1 replica. "
            + lib.optionalString (avail.isReason reason) "${reasonSentence reason} "
            + "Replicas added by the autoscaler would run without spread constraints or a PodDisruptionBudget.";
          fix = "Remove ${scaler.kind} '${scaler.metadata.name}', or raise the workload's availability ceiling if it safely runs multiple pods at once.";
        };

      claims = byNamespace (ofKind [ "PersistentVolumeClaim" ]);
      claimOf =
        r: name:
        lib.findFirst (c: nameOf c.rawManifest.metadata.name == name) null (claims.${namespaceOf r} or [ ]);
      # Only these access modes let pods on several nodes mount one claim.
      shareable =
        c:
        builtins.any (
          m:
          builtins.elem m [
            "ReadWriteMany"
            "ReadOnlyMany"
          ]
        ) (listOr ((attrsOr (c.rawManifest.spec or null)).accessModes or null));
      volumeClaims =
        r:
        builtins.filter (v: v != null) (
          map
            (
              v:
              let
                claimName = (attrsOr ((attrsOr v).persistentVolumeClaim or null)).claimName or null;
              in
              if claimName == null then null else nameOf claimName
            )
            (
              listOr (
                (attrsOr (attrsOr (attrsOr r.rawManifest.spec.template or null).spec or null)).volumes or null
              )
            )
        );
      unshareableClaimsOf =
        r:
        builtins.filter (
          name:
          let
            c = claimOf r name;
          in
          c != null && !(shareable c)
        ) (volumeClaims r);
      multiReplica =
        r:
        let
          replicas = r.rawManifest.spec.replicas or null;
        in
        if builtins.isInt replicas then replicas > 1 else replicas == null;
      sharedClaims = builtins.filter (r: multiReplica r && unshareableClaimsOf r != [ ]) workloads;
      sharedClaimMessage =
        r:
        let
          m = r.rawManifest;
          names = unshareableClaimsOf r;
        in
        {
          instance = ownerOf r;
          id = "K3658";
          object = objectOf r;
          message =
            "${m.kind} '${m.metadata.name}' can run multiple replicas at availability \"${levelOf r}\", and each pod mounts PersistentVolumeClaim ${
              lib.concatMapStringsSep ", " (n: "'${n}'") names
            }, which lacks `ReadWriteMany` or `ReadOnlyMany` access and can mount on only one node at a time. "
            + "Because Kix places replicas on separate nodes, all replicas after the first would remain Pending and the PodDisruptionBudget would block node drains.";
          fix =
            if (m.spec.replicas or null) == null && scalerOf r == null then
              "Set spec.replicas = 1: Kubernetes runs one replica when it is unset, but Kix keeps an unset count apart as if it may be several. "
              + "To run several, give the claim the ReadWriteMany access mode on a storage class that supports it."
            else
              "Configure the claim with `ReadWriteMany` (or `ReadOnlyMany`) on a storage class that supports multi-node mounts, "
              + "run 1 replica with `availability = { max = \"none\"; reason = \"...\"; }` on the workload builder, "
              + "or (on a StatefulSet) use `volumeClaimTemplates` so each replica gets its own claim.";
        };
    in
    map fixedAndScaledMessage fixedAndScaled
    ++ map scaledOverZonesMessage scaledOverZones
    ++ map noneScaledMessage noneScaled
    ++ map sharedClaimMessage sharedClaims;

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
