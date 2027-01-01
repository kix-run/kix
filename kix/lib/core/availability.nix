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
#
# At `node` and `zone` a workload's replicas are limited per node (or per
# zone): one each unless the workload sets `replicasPerDomain`. A replica
# that has no free node waits Pending instead of sharing a node.
{ lib }:

let
  inherit (import ./error.nix { inherit lib; }) fail failFor;
  inherit (import ./util.nix { inherit lib; })
    reasonSentence
    attrsOr
    listOr
    ;
  labelSelector = import ./label-selector.nix { inherit lib; };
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

  # Return true when `v` is a string with more than blanks in it. A reason
  # of "" or " " says nothing, so every check that asks for one refuses it.
  isReason = v: builtins.isString v && lib.trim v != "";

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
    else if value ? reason && !isReason value.reason then
      fail {
        instance = where;
        message =
          if builtins.isString value.reason then
            "meta.availability.reason cannot be empty or whitespace."
          else
            "meta.availability.reason must be a string, got ${builtins.typeOf value.reason}.";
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

  # A `minDomains` above any real number of nodes or zones. The scheduler
  # then counts the emptiest domain as holding no pods of the set, always,
  # so `maxSkew` becomes a plain limit on the pods of the set one domain
  # may hold. It holds whatever the node count, node selectors, or replica
  # count. 2147483647 is the largest value Kubernetes accepts.
  aboveAnyDomainCount = 2147483647;

  # Return true when topology spread constraint `c` limits the pods of its
  # set per domain (`aboveAnyDomainCount`).
  isDomainLimit =
    c:
    (c.whenUnsatisfiable or null) == "DoNotSchedule" && (c.minDomains or null) == aboveAnyDomainCount;

  # Return `{ <topology key> = <replicas per domain>; }` for the limits a set
  # at `level` must have: one per node at `node`, and one per zone at
  # `zone`. `perDomain` replaces that one (`replicasPerDomain.count`). A
  # zone that may hold more than one replica also needs one per node, so
  # its replicas still share no node.
  requiredLimits =
    {
      level,
      topology,
      perDomain ? 1,
    }:
    if level == "zone" then
      {
        ${topology.zoneKey} = perDomain;
      }
      // lib.optionalAttrs (perDomain > 1) { ${topology.hostKey} = 1; }
    else if level == "node" then
      { ${topology.hostKey} = perDomain; }
    else
      { };

  # Return `{ <topology key> = <maxSkew>; }` for the limits `spreadConstraints`
  # builds: `requiredLimits`, and at `zone` one per node as well. On a
  # cluster without the zone key in `failureDomainKeys` a `zone` set gets
  # one per node, so it is never placed more loosely than at `node`.
  derivedLimits =
    {
      level,
      topology,
      perDomain ? 1,
    }:
    let
      has = key: builtins.elem key topology.failureDomainKeys;
    in
    if level == "zone" && has topology.zoneKey then
      {
        ${topology.zoneKey} = perDomain;
      }
      // lib.optionalAttrs (has topology.hostKey) { ${topology.hostKey} = 1; }
    else if level == "zone" && has topology.hostKey then
      { ${topology.hostKey} = 1; }
    else if level == "node" && has topology.hostKey then
      { ${topology.hostKey} = perDomain; }
    else
      { };

  # Return the key an instance entry gives an object: `<Kind>/<name>`.
  objectKey = kind: name: "${kind}/${builtins.unsafeDiscardStringContext name}";

  # Validate `value`, a `replicasPerDomain` setting `{ count; reason; }`
  # written at `what`, and return it. `object` names the workload in the
  # error, or is null.
  checkReplicasPerDomain =
    {
      value,
      what,
      object ? null,
      fail ? failFor { instance = null; },
    }:
    let
      unknown = builtins.attrNames (
        removeAttrs value [
          "count"
          "reason"
        ]
      );
      count = value.count or null;
      refuse = e: fail (e // lib.optionalAttrs (object != null) { inherit object; });
    in
    if !builtins.isAttrs value || unknown != [ ] then
      refuse {
        id = "K5726";
        message =
          if builtins.isAttrs value then
            "${what} has unknown ${if builtins.length unknown == 1 then "attribute" else "attributes"} ${
              lib.concatMapStringsSep ", " (k: "`${k}`") unknown
            }; only `count` and `reason` are allowed."
          else
            "${what} must be `{ count; reason; }`, got ${builtins.typeOf value}.";
        fix = "Set ${what} to `{ count = 2; reason = \"...\"; }`, or remove it to keep the default limit of 1 replica per node or zone.";
      }
    else if !builtins.isInt count || count < 2 then
      refuse {
        id = "K5726";
        message =
          if !(value ? count) then
            "${what} is missing `count`, which must be an integer of 2 or more."
          else
            "`count` in ${what} must be an integer of 2 or more, got ${
              if builtins.isInt count then toString count else builtins.typeOf count
            }.";
        fix = "Set `count` to 2 or more, or remove ${what} to keep the default limit of 1 replica per node or zone.";
      }
    else if !isReason (value.reason or null) then
      refuse {
        id = "K4173";
        message =
          if !(value ? reason) then
            "${what} is missing `reason`, which must explain why multiple replicas can share a node or zone."
          else if builtins.isString value.reason then
            "`reason` in ${what} cannot be empty or whitespace; it must explain why multiple replicas can share a node or zone."
          else
            "`reason` in ${what} must be a string explaining why multiple replicas can share a node or zone, got ${builtins.typeOf value.reason}.";
        fix = "Set `reason` to a short explanation, for example `reason = \"Workers scale with queue depth past the node count.\";`.";
      }
    else
      value;

  # Validate `value`, a `surge` setting `{ reason; }` written at `what`, and
  # return it. `object` names the workload in the error, or is null.
  checkSurge =
    {
      value,
      what,
      object ? null,
      fail ? failFor { instance = null; },
    }:
    let
      unknown =
        if builtins.isAttrs value then builtins.attrNames (removeAttrs value [ "reason" ]) else [ ];
    in
    if builtins.isAttrs value && builtins.attrNames value == [ "reason" ] && isReason value.reason then
      value
    else
      fail (
        {
          id = "K1335";
          message =
            if !builtins.isAttrs value then
              "${what} must be `{ reason = \"...\"; }`, got ${builtins.typeOf value}."
            else if unknown != [ ] then
              "${what} has unknown ${if builtins.length unknown == 1 then "attribute" else "attributes"} ${
                lib.concatMapStringsSep ", " (k: "`${k}`") unknown
              }; only `reason` is allowed."
            else if !(value ? reason) then
              "${what} is missing `reason`."
            else if builtins.isString value.reason then
              "`reason` in ${what} cannot be empty or whitespace."
            else
              "`reason` in ${what} must be a string, got ${builtins.typeOf value.reason}.";
          fix = "Set ${what} to `{ reason = \"...\"; }` explaining why this Deployment must start new pods before stopping old ones.";
        }
        // lib.optionalAttrs (object != null) { inherit object; }
      );

  # Return true when Deployment `strategy` (`{ }` when unset) lets a
  # rollout start pods above the replica count. Kubernetes sets an unset
  # strategy, and an unset `maxSurge`, to 25%.
  strategyCanSurge =
    strategy:
    (strategy.type or "RollingUpdate") != "Recreate"
    && !(builtins.elem (strategy.rollingUpdate.maxSurge or null) [
      0
      "0"
      "0%"
    ]);

  # The strategy a Deployment gets at `node` and `zone` when its author
  # sets none: stop one old pod, then start its replacement.
  noSurgeStrategy = {
    type = "RollingUpdate";
    rollingUpdate = {
      maxSurge = 0;
      maxUnavailable = 1;
    };
  };

  # Return the part of a PodDisruptionBudget's spec that lets
  # `maxUnavailable` of `replicas` pods be evicted at once. Kubernetes reads
  # `maxUnavailable` against the replica count of the pods' owner. Where pods
  # have no owner (`capabilities.podOwners = false`) it then allows no
  # eviction at all, so the count is written out. With `replicas = null`, an
  # autoscaler sets the count and one pod stays.
  budget =
    {
      capabilities,
      replicas,
      maxUnavailable,
    }:
    if (capabilities.podOwners or null) != false then
      { inherit maxUnavailable; }
    else
      { minAvailable = if replicas == null then 1 else lib.max 0 (replicas - maxUnavailable); };

  # Build `topologySpreadConstraints` for pods at `level` selected by
  # `selector` (`matchLabels`). Returns one constraint per failure-domain key
  # in `topology`, or `[ ]` on a single-node cluster. At `node` the host key
  # limits the pods per node to one, or to `replicasPerDomain.count`. At
  # `zone` the zone key limits the pods per zone the same way, and the host
  # key limits them to one per node. Every other constraint is best effort.
  # For `kind = "Deployment"` below `node`, or with a `surge` setting,
  # `matchLabelKeys` makes a rollout count the pods of each revision apart,
  # so a surge pod is not held back by the old revision. A Deployment at
  # `node` or `zone` that does not surge gets no `matchLabelKeys`: its new
  # pods must count the old pods, or a new pod can start on a node whose old
  # pod is still running. Packages use this for operator-managed operands
  # whose CRs accept pod topology spread constraints.
  spreadConstraints =
    {
      level,
      selector,
      topology,
      kind ? null,
      replicasPerDomain ? null,
      # The Deployment's `surge` setting `{ reason; }`, or null when it
      # does not surge.
      surge ? null,
    }:
    let
      perDomain =
        if replicasPerDomain == null || !(atLeast "node" level) then
          1
        else
          (checkReplicasPerDomain {
            value = replicasPerDomain;
            what = "the replicasPerDomain argument of kix.availability.spreadConstraints";
          }).count;
      limits = derivedLimits { inherit level topology perDomain; };
      countsRevisionsApart = kind == "Deployment" && (limits == { } || surge != null);
    in
    map (
      key:
      let
        limited = limits ? ${key};
      in
      {
        topologyKey = key;
        maxSkew = limits.${key} or 1;
        labelSelector.matchLabels = selector;
      }
      # A limit counts the pods on every node, so a pod on a cordoned or
      # tainted node, or on a node the pod's node selector leaves out, still
      # fills its zone. A best-effort constraint leaves out tainted nodes
      # (`Honor`), so it does not pull pods toward control-plane nodes they
      # cannot use.
      // (
        if limited then
          {
            whenUnsatisfiable = "DoNotSchedule";
            minDomains = aboveAnyDomainCount;
            nodeTaintsPolicy = "Ignore";
            nodeAffinityPolicy = "Ignore";
          }
        else
          {
            whenUnsatisfiable = "ScheduleAnyway";
            nodeTaintsPolicy = "Honor";
          }
      )
      // lib.optionalAttrs countsRevisionsApart { matchLabelKeys = [ "pod-template-hash" ]; }
    ) topology.failureDomainKeys;

  # Return true when every pod that carries `labels` matches label selector
  # `selector`, whatever its other labels. An empty selector selects no pod
  # in a spread constraint or an affinity term, so it is never implied. A
  # `DoesNotExist` or `NotIn` on a key `labels` lacks depends on labels Kix
  # cannot see, so it is not implied either.
  impliedBy =
    labels: selector:
    let
      matchLabels = attrsOr (selector.matchLabels or null);
      holds =
        e:
        let
          key = e.key or null;
          has = builtins.isString key && labels ? ${key};
          values = listOr (e.values or null);
          operator = e.operator or null;
        in
        builtins.isAttrs e
        && has
        && (
          if operator == "In" then
            builtins.elem labels.${key} values
          else if operator == "NotIn" then
            !(builtins.elem labels.${key} values)
          else
            operator == "Exists"
        );
    in
    builtins.isAttrs selector
    && !labelSelector.isEmpty selector
    && builtins.all (k: labels ? ${k} && labels.${k} == matchLabels.${k}) (
      builtins.attrNames matchLabels
    )
    && builtins.all holds (listOr (selector.matchExpressions or null));

  # Return sentences that say how pod spec `podSpec` lets the replicas of a
  # set at `level` share a node or zone, or [ ] when its placement keeps
  # them within `requiredLimits`. A key's limit is a `DoNotSchedule` spread
  # constraint with `minDomains` at `aboveAnyDomainCount` whose selector
  # every pod of the set matches (`impliedBy` the set's selector labels,
  # `setLabels`) and that allows no more than the limit, or a required pod
  # anti-affinity term that selects them in their own `namespace`. Either
  # must count every pod of the set, so it may not set `matchLabelKeys`
  # unless the Deployment declares a surge, an anti-affinity term may not
  # set `mismatchLabelKeys`, and a zone limit must count the pods on tainted
  # nodes and on nodes the pod's node selector leaves out. A pod spec that
  # names its node or another scheduler skips the spread altogether.
  separationProblems =
    {
      level,
      podSpec,
      # The labels every pod of the set carries: the set's
      # `spec.selector.matchLabels`, or an operator's selector.
      setLabels,
      namespace,
      topology,
      replicasPerDomain ? null,
      surge ? null,
    }:
    let
      perDomain = if replicasPerDomain == null then 1 else replicasPerDomain.count;
      limits = requiredLimits { inherit level topology perDomain; };
      labels = attrsOr setLabels;
      selectsOwn = impliedBy labels;
      countsEveryRevision = c: listOr (c.matchLabelKeys or null) == [ ] || surge != null;
      nodeName = podSpec.nodeName or null;
      schedulerName = podSpec.schedulerName or null;
      bypassesScheduler =
        lib.optional (
          nodeName != null && nodeName != ""
        ) "Its pod template sets `nodeName`, pinning every replica to a single node."
        ++
          lib.optional (schedulerName != null && schedulerName != "" && schedulerName != "default-scheduler")
            "Its pod template sets `schedulerName = \"${toString schedulerName}\"`, which may not enforce topology spread constraints.";
      antiAffinity = attrsOr ((attrsOr (podSpec.affinity or null)).podAntiAffinity or null);
      # A term with neither `namespaces` nor `namespaceSelector` counts the
      # pod's own namespace. An empty `namespaceSelector` counts every
      # namespace.
      coversOwnNamespace =
        t:
        let
          names = listOr (t.namespaces or null);
          selector = t.namespaceSelector or null;
        in
        (names == [ ] && selector == null)
        || builtins.elem namespace names
        || (builtins.isAttrs selector && labelSelector.isEmpty selector);

      keyProblems =
        key: max:
        let
          domain = if key == topology.zoneKey then "zone" else "node";
          on = if domain == "zone" then "in" else "on";
          onKey = builtins.filter (c: (c.topologyKey or null) == key);
          spreads = onKey (listOr (podSpec.topologySpreadConstraints or null));
          required = onKey (listOr (antiAffinity.requiredDuringSchedulingIgnoredDuringExecution or null));
          preferred = onKey (
            map (t: attrsOr (t.podAffinityTerm or null)) (
              listOr (antiAffinity.preferredDuringSchedulingIgnoredDuringExecution or null)
            )
          );

          hard = c: (c.whenUnsatisfiable or null) == "DoNotSchedule";
          capsEachDomain = c: builtins.isInt (c.minDomains or null) && c.minDomains >= aboveAnyDomainCount;
          withinLimit = c: builtins.isInt (c.maxSkew or null) && c.maxSkew <= max;
          # Kubernetes leaves `nodeTaintsPolicy` at `Ignore` and
          # `nodeAffinityPolicy` at `Honor` when unset.
          countsEveryNode =
            c:
            domain == "node"
            || ((c.nodeTaintsPolicy or "Ignore") == "Ignore" && (c.nodeAffinityPolicy or "Honor") == "Ignore");
          isLimit =
            c:
            hard c
            && capsEachDomain c
            && selectsOwn (c.labelSelector or null)
            && withinLimit c
            && countsEveryRevision c
            && countsEveryNode c;
          separates =
            t:
            selectsOwn (t.labelSelector or null)
            && coversOwnNamespace t
            && countsEveryRevision t
            && listOr (t.mismatchLabelKeys or null) == [ ];

          drain = "so a node drain can place an evicted replica alongside another ${on} the same ${domain}, where it stays";
          spreadProblem =
            c:
            if !(hard c) then
              "Its topology spread constraint on `${key}` uses `ScheduleAnyway`, which the scheduler can ignore."
            else if !(c ? minDomains) || c.minDomains == null then
              "Its `DoNotSchedule` spread constraint on `${key}` omits `minDomains`, ${drain}."
            else if !(capsEachDomain c) then
              "Its `DoNotSchedule` spread constraint on `${key}` sets `minDomains = ${builtins.toJSON c.minDomains}` (below ${toString aboveAnyDomainCount}), ${drain}."
            else if !(selectsOwn (c.labelSelector or null)) then
              "Its spread constraint on `${key}` does not match every pod of the workload (an empty `labelSelector` matches no pods, and every selector key must be fixed by the workload's pod selector), leaving unmatched pods uncounted."
            else if !(withinLimit c) then
              "Its spread constraint on `${key}` sets `maxSkew = ${
                builtins.toJSON (c.maxSkew or null)
              }`, exceeding the limit of ${toString max} per ${domain}."
            else if !(countsEveryRevision c) then
              "Its spread constraint on `${key}` sets `matchLabelKeys`, counting each rollout revision separately so a new pod can start ${on} the same ${domain} before the old pod terminates."
            else
              "Its spread constraint on `${key}` excludes pods on tainted or unmatched nodes (`nodeTaintsPolicy` or `nodeAffinityPolicy` is `Honor`), allowing a replacement pod during a cordon to schedule into a zone that already runs a replica. Set both policies to `Ignore`.";
          termProblem =
            t:
            if !(selectsOwn (t.labelSelector or null)) then
              "Its required pod anti-affinity on `${key}` does not select every pod of the workload."
            else if !(coversOwnNamespace t) then
              "Its required pod anti-affinity on `${key}` does not cover the workload's own namespace (`${namespace}`)."
            else if listOr (t.mismatchLabelKeys or null) != [ ] then
              "Its required pod anti-affinity on `${key}` sets `mismatchLabelKeys`, excluding sibling pods with matching labels."
            else
              "Its required pod anti-affinity on `${key}` sets `matchLabelKeys`, counting each rollout revision separately.";
          found =
            map spreadProblem spreads
            ++ map termProblem required
            ++ lib.optional (
              preferred != [ ]
            ) "Its pod anti-affinity on `${key}` is only preferred, which the scheduler can ignore.";
        in
        if builtins.any isLimit spreads || builtins.any separates required then
          [ ]
        else if found == [ ] then
          [
            "It has no `DoNotSchedule` topology spread constraint or required pod anti-affinity on `${key}`."
          ]
        else
          found;
    in
    lib.optionals (limits != { }) bypassesScheduler
    ++ builtins.concatLists (lib.mapAttrsToList keyProblems limits);

  # Return the errors in the placement of pods an operator renders from a
  # custom resource, as the build finds them in the Deployments and
  # StatefulSets Kix renders: replicas that may share a node or zone
  # ([K3077]), more replicas than the declared zones hold ([K1040]), and a
  # rollout that starts surge pods ([K1335]). Kix cannot see such pods, so
  # a package checks the values it puts in the custom resource, after the
  # user's overrides. `what` names the pods in messages, such as "The
  # vminsert Deployment", and `option` the package option that can change
  # their placement. Each error is a record for `scope.fail`.
  operandProblems =
    {
      level,
      what,
      option,
      # The replica count, or null when an autoscaler sets it.
      replicas,
      # The pod spec fields that place the pods: `topologySpreadConstraints`,
      # `affinity`, and any `nodeName` or `schedulerName`.
      podSpec,
      # The labels every pod of the set carries, such as the operator's
      # selector for it. A spread constraint must select every pod that
      # carries them.
      podLabels,
      namespace,
      # `cluster.topology` and `cluster.capabilities.availabilityZones`.
      topology,
      zones,
      # The rollout of a Deployment, as `spec.strategy`, or null when the
      # operator renders a StatefulSet.
      strategy ? null,
      replicasPerDomain ? null,
    }:
    let
      needsLimit =
        atLeast "node" level && (if builtins.isInt replicas then replicas > 1 else replicas == null);
      domain = if level == "zone" then "zone" else "node";
      lower = if level == "zone" then "node" else "pod";
      separation = separationProblems {
        inherit
          level
          podSpec
          namespace
          topology
          replicasPerDomain
          ;
        setLabels = podLabels;
      };
      zoneLimit = lib.findFirst (c: isDomainLimit c && (c.topologyKey or null) == topology.zoneKey) null (
        listOr (podSpec.topologySpreadConstraints or null)
      );
      perZone = if zoneLimit != null then zoneLimit.maxSkew else (replicasPerDomain.count or 1);
      zoneCount = if builtins.isList zones then builtins.length zones else null;
      overZones =
        level == "zone" && builtins.isInt replicas && zoneCount != null && replicas > zoneCount * perZone;
      waiting = replicas - zoneCount * perZone;
    in
    lib.optional (replicas != null && !builtins.isInt replicas) {
      id = "K0523";
      inherit option;
      message = "${what} requests ${builtins.toJSON replicas} replicas, which is not an integer.";
      fix = "Set the replica count to an integer, such as 3.";
    }
    ++ lib.optional (needsLimit && separation != [ ]) {
      id = "K3077";
      inherit option;
      message =
        "${what} runs at availability \"${level}\", which requires replicas to run on separate ${domain}s, but its pod placement allows replicas to share a ${domain}. "
        + lib.concatStringsSep " " separation;
      fix = "Remove custom placement from `${option}` so the package's derived spread constraints apply, or lower `availability` on this instance to \"${lower}\".";
    }
    ++ lib.optional (needsLimit && strategy != null && strategyCanSurge strategy) {
      id = "K1335";
      inherit option;
      message =
        "${what} limits replicas per ${domain}, but its rollout allows surge pods (maxSurge is unset or greater than 0). "
        + "Extra rollout pods would either stay Pending or share a ${domain} with running pods.";
      fix = "Set `maxSurge = 0` (or `Recreate`) in `${option}`, remove the rollout strategy override from `${option}` so the package default applies, or lower `availability` on this instance to \"${lower}\".";
    }
    ++ lib.optional (needsLimit && overZones) {
      id = "K1040";
      inherit option;
      message =
        "${what} requests ${toString replicas} replicas, but availability \"zone\" allows at most ${toString perZone} per zone across the ${toString zoneCount} "
        + "declared ${
          if zoneCount == 1 then "zone" else "zones"
        } (cluster.capabilities.availabilityZones), "
        + "leaving ${toString waiting} ${
          if waiting == 1 then "replica" else "replicas"
        } permanently Pending.";
      fix = "Lower the replica count to ${toString (zoneCount * perZone)} or fewer, declare more zones in `cluster.capabilities.availabilityZones`, or set `availability = \"node\"` on this instance.";
    };

  # Return `{ replicasPerDomain; surge; }` for workload `kind` `name` of an
  # instance whose resolved availability is `availability`. The instance's
  # entry for the object wins over the builder's argument. Each is null when
  # neither sets it.
  placementOf =
    {
      availability,
      kind,
      name,
      replicasPerDomain,
      surge,
    }:
    let
      key = objectKey kind name;
      entries = availability.objectEntries or { };
    in
    {
      replicasPerDomain = (entries.replicasPerDomain or { }).${key} or replicasPerDomain;
      surge = (entries.surge or { }).${key} or surge;
    };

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
      # The instance's `replicasPerDomain` and `surge` entries, keyed
      # `<Kind>/<name>`.
      replicasPerDomain ? { },
      surge ? { },
      where,
    }:
    let
      entryPath =
        option: key: "instances.${builtins.replaceStrings [ "/" ] [ "." ] where}.${option}.\"${key}\"";
      instanceFail = failFor { instance = where; };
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
      declaredZones = capabilities.availabilityZones or null;
      # Zone spread needs zones to spread across. Without two declared zones
      # Kix has no zone key, and the zone limit would not exist. A cluster
      # with one node gets the error about its nodes instead.
      zonesMissing = requested == "zone" && (declaredZones == null || builtins.length declaredZones < 2);
    in
    {
      inherit
        level
        requested
        capped
        ;
      substrateProblem =
        if zonesMissing && sub.level != "none" then
          {
            instance = where;
            id = "K8462";
            message =
              "${requestedFrom} is \"zone\", which requires two or more entries in cluster.capabilities.availabilityZones, but this cluster declares "
              + (
                if declaredZones == null then
                  "none"
                else if declaredZones == [ ] then
                  "an empty list"
                else
                  "only one"
              )
              + ". Without at least two declared zones, Kix cannot spread replicas across zones.";
            fix =
              "Set `cluster.capabilities.availabilityZones` to a list of two or more zone names, "
              + "or lower `${requestedFrom}` to \"node\".";
          }
        else if overSubstrate && sub.certain then
          {
            instance = where;
            message = "${requestedFrom} is \"${requested}\", which requires ${needs}, but this cluster's capabilities support at most \"${sub.level}\".";
            fix =
              "Lower ${requestedFrom} to \"${sub.level}\" (or lower)."
              + "\nIf this cluster has the required nodes or zones, declare ${needs} in your cluster definition.";
          }
        else
          null;
      ceiling = packageCeiling;
      ceilingReason = if packageCeiling == null then null else ceilingReason;
      # Each entry is checked when it is read.
      objectEntries = {
        replicasPerDomain = lib.mapAttrs (
          key: value:
          checkReplicasPerDomain {
            inherit value;
            what = entryPath "replicasPerDomain" key;
            fail = instanceFail;
          }
        ) replicasPerDomain;
        surge = lib.mapAttrs (
          key: value:
          checkSurge {
            inherit value;
            what = entryPath "surge" key;
            fail = instanceFail;
          }
        ) surge;
      };
      substrate = sub;
      warnings =
        lib.optional (overSubstrate && !sub.certain && !zonesMissing) {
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
    isReason
    rank
    checkCeiling
    ceilingOfMeta
    ceilingReasonOfMeta
    underCeiling
    atLeast
    pick
    substrate
    failureDomainKeys
    aboveAnyDomainCount
    isDomainLimit
    requiredLimits
    derivedLimits
    separationProblems
    budget
    operandProblems
    objectKey
    checkReplicasPerDomain
    checkSurge
    strategyCanSurge
    noSurgeStrategy
    spreadConstraints
    placementOf
    resolve
    ;
}
