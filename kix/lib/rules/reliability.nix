# Built-in scorecard rules for container resource bounds, probes, and
# graceful shutdown.

{ lib }:

let
  inherit (import ../core/util.nix { inherit lib; }) listOr attrsOr reasonSentence;
  inherit (import ../core/pod-spec.nix { inherit lib; }) podSpecOf;
  workloadKinds = import ../core/workload-kinds.nix { inherit lib; };
  avail = import ../core/availability.nix { inherit lib; };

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
  # resource, so this rule does not check them. The build refuses the same
  # placement in a managed instance with [K3077], so the rule reports what
  # reaches the scorecard another way.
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
        # The workload's `{ reason; }` surge setting, or null.
        surge ? null,
        # The cluster's `cluster.topology`, or null.
        topology ? null,
        ...
      }:
      let
        domain = if availability == "zone" then "zone" else "node";
        replicas = resource.spec.replicas or null;
        # The plugin derives spread for the same workloads: more than one
        # replica, or a count left to an autoscaler.
        multiReplica = if builtins.isInt replicas then replicas > 1 else replicas == null;
        # A single-node cluster has nothing to spread across, and a `zone`
        # cluster without declared zones fails the build.
        checked =
          topology != null
          && availability != null
          && avail.atLeast "node" availability
          && multiReplica
          && topology.failureDomainKeys != [ ]
          && (availability != "zone" || builtins.elem topology.zoneKey topology.failureDomainKeys);
        kind = resource.kind;
        name = resource.metadata.name or "unnamed";
        objectKey = avail.objectKey kind name;
        problems = avail.separationProblems {
          level = availability;
          podSpec = podSpecOf resource;
          setLabels = attrsOr ((attrsOr (resource.spec.selector or null)).matchLabels or null);
          namespace = resource.metadata.namespace or namespaceName;
          inherit topology replicasPerDomain;
          surge = if kind == "Deployment" then surge else null;
        };
        perDomainHint =
          "To allow multiple replicas per ${domain}, set "
          + "`instances.${namespaceName}.${instanceName}.replicasPerDomain.\"${objectKey}\" = { count = <n>; reason = \"...\"; };` "
          + "(or `replicasPerDomain` on the workload builder) and enforce that limit.";
      in
      lib.optional (checked && problems != [ ]) {
        message =
          "${kind} '${name}' runs at availability \"${availability}\", so its replicas must stay separated across ${domain}s, but its pod placement allows replicas to share a ${domain}. "
          + lib.concatStringsSep " " problems
          + " Remove custom `topologySpreadConstraints` and placement overrides so Kix derives a limit of 1 replica per ${domain}, "
          + "or build spread constraints with `kix.availability.spreadConstraints`. "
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
