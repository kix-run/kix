# Built-in scorecard rules for container resource bounds, probes, and
# graceful shutdown.

{ lib }:

let
  inherit (import ../core/util.nix { inherit lib; }) listOr attrsOr reasonSentence;
  inherit (import ../core/pod-spec.nix { inherit lib; }) podSpecOf;
  workloadKinds = import ../core/workload-kinds.nix { inherit lib; };
  avail = import ../core/availability.nix { inherit lib; };
  labelSelector = import ../core/label-selector.nix { inherit lib; };

  # Return what is wrong with how workload `resource` keeps its replicas
  # apart on topology key `key`, as sentences, or [ ] when a spread
  # constraint limits its replicas per domain or a required anti-affinity
  # term keeps them apart. `domain` is "node" or "zone".
  separationProblems =
    {
      resource,
      key,
      domain,
    }:
    let
      podSpec = podSpecOf resource;
      ownLabels = attrsOr ((resource.spec.template.metadata or { }).labels or null);
      selectsOwn = selector: builtins.isAttrs selector && labelSelector.matches selector ownLabels;
      onKey = builtins.filter (c: (c.topologyKey or null) == key);

      spreads = onKey (listOr (podSpec.topologySpreadConstraints or null));
      antiAffinity = attrsOr ((attrsOr (podSpec.affinity or null)).podAntiAffinity or null);
      required = onKey (listOr (antiAffinity.requiredDuringSchedulingIgnoredDuringExecution or null));
      preferred = onKey (
        map (t: attrsOr (t.podAffinityTerm or null)) (
          listOr (antiAffinity.preferredDuringSchedulingIgnoredDuringExecution or null)
        )
      );

      hard = c: (c.whenUnsatisfiable or null) == "DoNotSchedule";
      # Any `minDomains` at or above the limit form makes the scheduler
      # count the emptiest domain as empty, so `maxSkew` caps each domain.
      isLimit = c: builtins.isInt (c.minDomains or null) && c.minDomains >= avail.aboveAnyDomainCount;
      limits = builtins.filter (c: hard c && isLimit c && selectsOwn (c.labelSelector or null)) spreads;
      separatingTerms = builtins.filter (t: selectsOwn (t.labelSelector or null)) required;

      drain = "so a node drain can place an evicted replica alongside another ${
        if domain == "zone" then "in" else "on"
      } the same ${domain}, where it stays";
      spreadProblem =
        c:
        if !(hard c) then
          "Its topology spread constraint on `${key}` uses `ScheduleAnyway`, which the scheduler can ignore."
        else if !(c ? minDomains) || c.minDomains == null then
          "Its `DoNotSchedule` spread constraint on `${key}` sets no `minDomains`, ${drain}."
        else if !(isLimit c) then
          "Its `DoNotSchedule` spread constraint on `${key}` sets `minDomains = ${builtins.toJSON c.minDomains}` (below ${toString avail.aboveAnyDomainCount}), ${drain}."
        else
          "Its spread constraint on `${key}` does not select the workload's own pods.";
      found =
        map spreadProblem spreads
        ++ lib.optional (
          required != [ ]
        ) "Its required pod anti-affinity on `${key}` does not select the workload's own pods."
        ++ lib.optional (
          preferred != [ ]
        ) "Its pod anti-affinity on `${key}` is only preferred, which the scheduler can ignore.";
    in
    if limits != [ ] || separatingTerms != [ ] then
      [ ]
    else if found == [ ] then
      [
        "It has no `DoNotSchedule` topology spread constraint or required pod anti-affinity on `${key}`."
      ]
    else
      found;

  getContainers =
    resource:
    let
      podSpec = podSpecOf resource;
    in
    # Helm charts can render `initContainers: null`, and scorecard rules inspect
    # manifests before null fields are stripped.
    listOr (podSpec.containers or [ ]) ++ listOr (podSpec.initContainers or [ ]);

  getMainContainers = resource: listOr ((podSpecOf resource).containers or [ ]);

  isWorkload = resource: builtins.elem (resource.kind or "") workloadKinds.servingKinds;

  # Return a rule that reports each container and init container that does
  # not set `resources.<section>.<field>`. A limit rule reports nothing when
  # the cluster sets that field of `cluster.defaultLimits` to "none".
  resourceRule =
    {
      section,
      field,
      description,
      consequence ? "",
    }:
    let
      what = "${if field == "cpu" then "CPU" else field} ${lib.removeSuffix "s" section}";
    in
    {
      inherit description;
      level = "manifest";
      severity = "warning";
      dependsOnClusterSettings = section == "limits";
      tags = [
        "reliability"
        "resources"
        "capacity"
      ];
      appliesTo = { resource, ... }: isWorkload resource;
      check =
        {
          resource,
          defaultLimits ? (import ../core/default-limits.nix).default,
          ...
        }:
        let
          asked = section != "limits" || defaultLimits.${field} != "none";
          missing = builtins.filter (c: !((c.resources or { }).${section} or { } ? ${field})) (
            getContainers resource
          );
        in
        lib.optionals asked (
          map (c: {
            container = c.name or null;
            message = "container '${c.name or "unnamed"}' has no ${what}${consequence}. Set resources.${section}.${field}.";
          }) missing
        );
    };

  # Return a rule that reports each main container without `probe`.
  probeRule =
    { probe, description }:
    {
      inherit description;
      level = "manifest";
      severity = "warning";
      tags = [
        "reliability"
        "observability"
      ];
      appliesTo = { resource, ... }: isWorkload resource;
      check =
        { resource, ... }:
        map (c: {
          container = c.name or null;
          message = "container '${c.name or "unnamed"}' has no ${probe}. Set ${probe} on the container.";
        }) (builtins.filter (c: !(c ? ${probe})) (getMainContainers resource));
    };
in
{
  hasCpuRequest = resourceRule {
    section = "requests";
    field = "cpu";
    description = "Every container should set a CPU request";
  };

  hasMemoryRequest = resourceRule {
    section = "requests";
    field = "memory";
    description = "Every container should set a memory request";
  };

  hasCpuLimit = resourceRule {
    section = "limits";
    field = "cpu";
    description = "Every container should set a CPU limit unless cluster.defaultLimits.cpu is \"none\"";
  };

  hasMemoryLimit = resourceRule {
    section = "limits";
    field = "memory";
    description = "Every container should set a memory limit unless cluster.defaultLimits.memory is \"none\"";
    consequence = ", so it can exhaust the node's memory";
  };

  hasLivenessProbe = probeRule {
    probe = "livenessProbe";
    description = "Workload containers should have a liveness probe";
  };

  hasReadinessProbe = probeRule {
    probe = "readinessProbe";
    description = "Workload containers should have a readiness probe";
  };

  # Kix sees the pod templates of the workloads a package or a Helm chart
  # builds. It cannot see the pods an operator renders from a custom
  # resource, so this rule does not check them.
  replicasSeparated = {
    description = "Multi-replica Deployments and StatefulSets at availability \"node\" or \"zone\" should enforce replica separation across nodes or zones";
    level = "manifest";
    severity = "error";
    tags = [
      "reliability"
      "availability"
    ];
    appliesTo = { resource, ... }: builtins.elem (resource.kind or "") workloadKinds.spreadKinds;
    check =
      {
        resource,
        namespaceName,
        instanceName,
        # The workload's resolved availability level, or null when the
        # caller does not know it.
        availability ? null,
        # The workload's `{ count; reason; }`, or null.
        replicasPerDomain ? null,
        # The cluster's `cluster.topology`, or null.
        topology ? null,
        ...
      }:
      let
        key =
          if topology == null || availability == null then null else avail.limitedKeyOf availability topology;
        domain = if availability == "zone" then "zone" else "node";
        replicas = resource.spec.replicas or null;
        # The plugin derives spread for the same workloads: more than one
        # replica, or a count left to an autoscaler.
        multiReplica = if builtins.isInt replicas then replicas > 1 else replicas == null;
        # A cluster without the level's key, such as one whose zones are
        # unknown at `zone`, has nothing to spread across. The library
        # warns about the missing capability.
        checked = key != null && multiReplica && builtins.elem key topology.failureDomainKeys;
        kind = resource.kind;
        name = resource.metadata.name or "unnamed";
        objectKey = avail.objectKey kind name;
        problems = separationProblems { inherit resource key domain; };
        perDomainHint =
          "If this workload needs more replicas than the cluster has ${domain}s, also set "
          + "`instances.${namespaceName}.${instanceName}.replicasPerDomain.\"${objectKey}\" = { count = <n>; reason = \"...\"; };` "
          + "(or `replicasPerDomain` on the workload builder).";
      in
      lib.optional (checked && problems != [ ]) {
        message =
          "${kind} '${name}' runs at availability \"${availability}\", so its replicas must stay separated across ${domain}s, but its pod placement allows replicas to share a ${domain}. "
          + lib.concatStringsSep " " problems
          + " Remove custom `topologySpreadConstraints` so Kix derives a limit of one replica per ${domain}, "
          + "or build them with `kix.availability.spreadConstraints`. "
          + perDomainHint;
      }
      ++ lib.optional (checked && replicasPerDomain != null) {
        detail = true;
        message = "${kind} '${name}' allows up to ${toString replicasPerDomain.count} replicas per ${domain} (`replicasPerDomain`). ${reasonSentence replicasPerDomain.reason}";
      };
  };

  hasTerminationGracePeriod = {
    description = "Workloads should set terminationGracePeriodSeconds";
    level = "manifest";
    severity = "info";
    tags = [
      "reliability"
      "operations"
    ];
    appliesTo = { resource, ... }: isWorkload resource;
    check =
      { resource, ... }:
      let
        podSpec = resource.spec.template.spec or { };
        grace = podSpec.terminationGracePeriodSeconds or null;
      in
      if grace == null || grace == 0 then
        [ { message = "terminationGracePeriodSeconds is not set or is 0"; } ]
      else
        [ ];
  };
}
