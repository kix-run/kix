# Compare the least use of a namespace's objects against the namespace's
# ResourceQuotas. `buildCluster` fails the build when the least use exceeds a
# quota, or when a container leaves unset a CPU or memory value a quota
# limits, because Kubernetes admission will reject some of those objects at
# deploy time. `eval/checks/quota.nix` collects each namespace's quotas and
# objects and calls `refusals` and `unsetRefusals`.
#
# Usage is keyed and valued as `vocab/usage.nix` describes. Built-in workload
# kinds with a known minimum pod count are included automatically, counted by
# their pods and containers only. Custom resources are included when their CRD
# declares `usesAtLeast` (via `scope.mkCRD` or `scope.mkCRDRef`): a function
# from the custom resource to its usage, which packages build with
# `kix.usage`.
#
# A refusal also lists what it could not count, so the reader knows the real
# usage may be higher: DaemonSets and CronJobs by name, and custom resources
# without `usesAtLeast` grouped by kind. A kind whose `usesAtLeast` returns
# `{ }` runs nothing and is left out of the message.
#
# Both refusal functions return error records (`core/error.nix`) with the id
# of the change that introduced the check.
{ lib }:

let
  inherit (import ../core/util.nix { inherit lib; }) listOr plain;
  workloadKinds = import ../core/workload-kinds.nix { inherit lib; };
  podSpec = import ../core/pod-spec.nix { inherit lib; };
  usage = import ../vocab/usage.nix { inherit lib; };
  inherit (usage)
    isCpu
    parse
    normalize
    ofPodSpec
    sum
    times
    ;

  id = "K9285";

  # Parse an integer field, returning `default` when it is null or non-numeric
  # (for example, when a Helm chart renders `replicas: null`).
  intOr =
    default: v:
    let
      parsed = builtins.tryEval (lib.toIntBase10 (plain v));
    in
    if builtins.isInt v then
      v
    else if v != null && parsed.success then
      parsed.value
    else
      default;

  ofPods = n: spec: times n (ofPodSpec spec);

  # Keys that count objects rather than measure a resource. Their values
  # print as plain numbers.
  isCount =
    key:
    builtins.elem key [
      "pods"
      "services"
      "secrets"
      "configmaps"
      "persistentvolumeclaims"
      "replicationcontrollers"
      "resourcequotas"
    ]
    || lib.hasPrefix "services." key
    || lib.hasPrefix "count/" key
    || lib.hasSuffix "/persistentvolumeclaims" key;
  # Built-in kinds that create pods. DaemonSets and CronJobs are listed so
  # `refusals` can report them as uncounted; their minimum pod count is not
  # known statically.
  inherit (workloadKinds) podKinds;
in
rec {
  inherit podKinds;

  # Return the minimum quota usage of `manifest`, or null when the kind cannot
  # be counted statically (DaemonSet, CronJob, or a custom resource without
  # `usesAtLeast`). `minReplicas` is the `minReplicas` of a targeting
  # HorizontalPodAutoscaler, if any. `declared` is the CRD's `usesAtLeast`
  # function, if any.
  useOf =
    {
      manifest,
      minReplicas ? null,
      declared ? null,
    }:
    let
      kind = plain (manifest.kind or "");
      spec = manifest.spec or { };
      template = spec.template.spec or { };
      parallelism = intOr 1 (spec.parallelism or null);
    in
    if declared != null then
      normalize (declared manifest)
    else if kind == "Pod" then
      ofPodSpec spec
    else if builtins.elem kind workloadKinds.replicaKinds then
      ofPods (if minReplicas != null then minReplicas else intOr 1 (spec.replicas or null)) template
    else if kind == "Job" && (spec.suspend or false) == true then
      ofPods 0 template
    else if kind == "Job" then
      ofPods (lib.min parallelism (intOr parallelism (spec.completions or null))) template
    else
      null;

  # Return the usage key a quota key charges. Kubernetes accepts `cpu`,
  # `memory`, and `ephemeral-storage` as shorthand for `requests.<resource>`.
  chargedKey =
    key:
    if
      builtins.elem key [
        "cpu"
        "memory"
        "ephemeral-storage"
      ]
    then
      "requests.${key}"
    else
      key;

  # Match a quota key and hard limit against `use`, returning `{ used; limit; }`
  # or null when the limit does not parse. A key no workload reports, such as
  # `services` when no custom resource declares any, is used 0, so it never
  # refuses a build.
  compare =
    use: key: hard:
    let
      limit = parse key hard;
    in
    if limit == null then
      null
    else
      {
        used = use.${chargedKey key} or 0;
        inherit limit;
      };

  # Format an integer usage value for `key` as a Kubernetes quantity string.
  format =
    key: n:
    let
      exact = unit: n >= unit && lib.mod n unit == 0;
    in
    if isCpu key then
      (if lib.mod n 1000 == 0 then toString (n / 1000) else "${toString n}m")
    else if isCount key then
      toString n
    else if exact (1024 * 1024 * 1024) then
      "${toString (n / (1024 * 1024 * 1024))}Gi"
    else if exact (1024 * 1024) then
      "${toString (n / (1024 * 1024))}Mi"
    else if exact 1024 then
      "${toString (n / 1024)}Ki"
    else
      toString n;

  # Describe an amount of `key` with its unit, such as "2 pods" or
  # "30Gi requests.storage".
  amount =
    key: n:
    if key == "pods" then
      "${toString n} ${if n == 1 then "pod" else "pods"}"
    else
      "${format key n} ${key}";

  # Name the objects Kubernetes rejects once `key` is at its limit.
  rejectedBy =
    key:
    if lib.hasPrefix "services" key then
      "Services"
    else if key == "persistentvolumeclaims" || lib.hasSuffix ".storage" key then
      "PersistentVolumeClaims"
    else if
      key == "pods" || isCpu key || lib.hasSuffix "memory" key || lib.hasSuffix "ephemeral-storage" key
    then
      "pods"
    else
      "objects";

  # Explain why `useOf` returns null for a built-in kind.
  uncountedReason =
    kind:
    if kind == "DaemonSet" then
      "1 pod per matching node (Kix does not know how many nodes the cluster has)"
    else if kind == "CronJob" then
      "pods start on a schedule (Kix does not know how many run at once)"
    else
      "usage is only known at deploy time";

  # Return one error record per CPU or memory value a quota in `quotas`
  # (`{ name; hard; }`) limits and a container in `resources` leaves unset.
  # Kubernetes' quota admission refuses a pod unless each of its containers
  # and init containers sets every one of `requests.cpu`, `requests.memory`,
  # `limits.cpu`, and `limits.memory` the quota limits (`cpu` and `memory`
  # stand for the requests). These count as setting a value:
  #   - the container's limit, for its request, because Kubernetes copies the
  #     limit into a missing request;
  #   - any pod-level `spec.resources` at all: Kubernetes then checks no
  #     container of the pod, whatever values the pod level sets;
  #   - a LimitRange in `resources` whose `Container` item gives a default:
  #     `default` or `max` for a limit, and those or `defaultRequest` or
  #     `min` for a request;
  #   - `filledRequests`, when the platform fills in missing requests itself,
  #     as GKE Autopilot does.
  # A workload that runs no pods is left out. `limitRangeOption` names the
  # option that gives the namespace a LimitRange, and `defaultLimits` is
  # `cluster.defaultLimits`; both only shape the message.
  unsetRefusals =
    {
      namespace,
      quotas,
      resources,
      filledRequests ? false,
      limitRangeOption ? null,
      defaultLimits ? { },
    }:
    let
      checkedKeys = [
        "requests.cpu"
        "requests.memory"
        "limits.cpu"
        "limits.memory"
      ];

      # Each checked key a quota limits, with the quota and the key as the
      # quota spells it.
      limited = builtins.concatMap (
        quota:
        map (spelled: {
          key = chargedKey spelled;
          inherit spelled;
          quota = quota.name;
        }) (builtins.filter (k: builtins.elem (chargedKey k) checkedKeys) (builtins.attrNames quota.hard))
      ) quotas;

      containerItems = builtins.concatMap (
        m: builtins.filter (item: (item.type or null) == "Container") (listOr (m.spec.limits or [ ]))
      ) (builtins.filter (m: (m.kind or "") == "LimitRange") resources);

      # Split `key` into whether it is a limit and the resource it names.
      partsOf =
        key:
        let
          parts = lib.splitString "." key;
        in
        {
          isLimit = builtins.head parts == "limits";
          resource = builtins.elemAt parts 1;
        };

      defaulted =
        key:
        let
          p = partsOf key;
          fields = [
            "default"
            "max"
          ]
          ++ lib.optionals (!p.isLimit) [
            "defaultRequest"
            "min"
          ];
        in
        (!p.isLimit && filledRequests)
        || builtins.any (
          item: builtins.any (field: (item.${field} or { }) ? ${p.resource}) fields
        ) containerItems;

      # Return whether a `resources` block (of a container or a pod) sets
      # the value for `key`.
      sets =
        key: values:
        let
          p = partsOf key;
        in
        (values.limits or { }) ? ${p.resource} || (!p.isLimit && (values.requests or { }) ? ${p.resource});

      runsPods =
        m:
        let
          use = useOf { manifest = m; };
        in
        use == null || (use.pods or 0) > 0;

      workloads = builtins.filter (m: builtins.elem (m.kind or "") podKinds && runsPods m) resources;

      # Return "Kind/name container c" for each container of `m` that
      # leaves `key` unset.
      unsetIn =
        key: m:
        let
          spec = podSpec.podSpecOf m;
          containers = listOr (spec.containers or [ ]) ++ listOr (spec.initContainers or [ ]);
        in
        if
          ((spec.resources or { }).requests or { }) != { } || ((spec.resources or { }).limits or { }) != { }
        then
          [ ]
        else
          map (c: "${plain m.kind}/${plain m.metadata.name} container ${plain (c.name or "?")}") (
            builtins.filter (c: !(sets key (c.resources or { }))) containers
          );

      refusalFor =
        key: entries:
        let
          unset = builtins.concatMap (unsetIn key) workloads;
          p = partsOf key;
          what = if p.isLimit then "limit" else "request";
          spelled = lib.unique (map (e: e.spelled) entries);
          quotaNames = lib.concatMapStringsSep " and " (n: "\"${n}\"") (
            lib.unique (map (e: e.quota) entries)
          );
          noDefaultLimit = p.isLimit && (defaultLimits.${p.resource} or "package") == "none";
          defaultField = if p.isLimit then "default" else "defaultRequest";
        in
        lib.optional (unset != [ ]) {
          inherit id;
          message = builtins.concatStringsSep "\n" (
            [
              "ResourceQuota ${quotaNames} in namespace \"${namespace}\" caps ${lib.concatStringsSep " and " spelled}, but these containers have no ${p.resource} ${what}:"
            ]
            ++ map (u: "  ${u}") unset
            ++ [
              "Kubernetes rejects pods in this namespace unless every container sets a ${p.resource} ${what}, so Kix stopped the build."
            ]
            ++ lib.optional noDefaultLimit "Note: `cluster.defaultLimits.${p.resource} = \"none\"` removes default ${p.resource} limits from packages."
          );
          fix =
            "Set a ${p.resource} ${what} on each listed container"
            +
              lib.optionalString (limitRangeOption != null)
                ", set a default with ${limitRangeOption} (using `type = \"Container\"` and `${defaultField}.${p.resource}`)"
            + ", or remove ${lib.concatStringsSep " and " spelled} from the quota.";
        };
    in
    builtins.concatLists (
      lib.mapAttrsToList (key: entries: lib.optionals (!defaulted key) (refusalFor key entries)) (
        builtins.groupBy (e: e.key) limited
      )
    );

  # Return one error record per quota key in `quotas` (`{ name; hard; }`)
  # that the minimum usage of `resources` and `customResources`
  # (`{ manifest; usesAtLeast; }`) exceeds. Each message lists the objects
  # that make up the total and the objects Kix could not count.
  refusals =
    {
      namespace,
      quotas,
      resources,
      customResources ? [ ],
    }:
    let
      nameOf = m: "${plain m.kind}/${plain m.metadata.name}";

      minReplicas = builtins.listToAttrs (
        map
          (
            m:
            lib.nameValuePair "${plain m.spec.scaleTargetRef.kind}/${plain m.spec.scaleTargetRef.name}" (
              intOr 1 (m.spec.minReplicas or null)
            )
          )
          (
            builtins.filter (
              m: (m.kind or "") == "HorizontalPodAutoscaler" && (m.spec.scaleTargetRef or { }) ? name
            ) resources
          )
      );

      found =
        map (m: {
          name = nameOf m;
          kind = plain m.kind;
          custom = false;
          use = useOf {
            manifest = m;
            minReplicas = minReplicas.${nameOf m} or null;
          };
        }) (builtins.filter (m: builtins.elem (m.kind or "") podKinds) resources)
        ++ map (c: {
          name = nameOf c.manifest;
          kind = plain c.manifest.kind;
          custom = true;
          use = useOf {
            inherit (c) manifest;
            declared = c.usesAtLeast;
          };
        }) customResources;

      # A declared usage of `{ }` says the kind runs nothing, so its objects
      # appear in neither list.
      counted = builtins.filter (f: f.use != null && f.use != { }) found;
      notCounted = builtins.filter (f: f.use == null) found;
      notCountedBuiltin = builtins.filter (f: !f.custom) notCounted;
      notCountedCustom = builtins.filter (f: f.custom) notCounted;
      total = sum (map (f: f.use) counted);

      # Group uncounted custom resources by kind, largest group first.
      customGroups = lib.sort (a: b: a.count > b.count || (a.count == b.count && a.kind < b.kind)) (
        lib.mapAttrsToList (kind: fs: {
          inherit kind;
          count = builtins.length fs;
        }) (builtins.groupBy (f: f.kind) notCountedCustom)
      );

      customGroupNames = builtins.concatStringsSep ", " (
        map (g: "${toString g.count} ${g.kind}") customGroups
      );

      # The built-in kinds Kix cannot count only use what their pods use, so
      # they are left out of the list for a key that counts something else
      # (storage, services, object counts).
      notCountedLinesFor =
        key:
        lib.optionals (rejectedBy key == "pods") (
          map (f: "  ${f.name}: ${uncountedReason f.kind}") notCountedBuiltin
        )
        ++ lib.optional (customGroups != [ ]) (
          if rejectedBy key == "pods" then
            "  ${customGroupNames}: pod usage is not declared by their packages (most custom resources create no pods, but Kix cannot verify this)"
          else
            "  ${customGroupNames}: usage is not declared by their packages (Kix cannot verify what they use)"
        );

      refusalFor =
        quota: key: hard: used:
        let
          charged = chargedKey key;
          contributing = builtins.filter (f: (f.use.${charged} or 0) > 0) counted;
          notCountedLines = notCountedLinesFor key;
          less =
            if key == "pods" then
              "run fewer pods"
            else if isCount key then
              "create fewer ${key}"
            else
              "use less ${key}";
        in
        {
          inherit id;
          message = builtins.concatStringsSep "\n" (
            [
              "namespace \"${namespace}\" exceeds ResourceQuota \"${quota.name}\" for ${key} (uses at least ${format key used}, limit is ${plain hard})"
              "Kubernetes will reject ${rejectedBy key} over this limit at deploy time."
              "Counted (${amount key used}):"
            ]
            ++ map (f: "  ${f.name}: ${amount key f.use.${charged}}") contributing
            ++ lib.optionals (notCountedLines != [ ]) (
              [ "Not counted (actual usage may be higher):" ] ++ notCountedLines
            )
          );
          fix = "Raise the ${key} limit in \"${quota.name}\" or ${less} in namespace \"${namespace}\".";
        };

      overOf =
        quota:
        builtins.filter (x: x != null) (
          lib.mapAttrsToList (
            key: hard:
            let
              c = compare total key hard;
            in
            if c != null && c.used > c.limit then refusalFor quota key hard c.used else null
          ) quota.hard
        );
    in
    lib.concatMap overOf quotas;
}
