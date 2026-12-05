# Built-in scorecard rules for container resource bounds, probes, graceful
# shutdown, and volume definitions.

{ lib }:

let
  normalize = import ../core/normalize.nix { inherit lib; };

  inherit (import ../core/util.nix { inherit lib; }) listOr;
  inherit (import ../core/pod-spec.nix { inherit lib; }) podSpecOf;
  workloadKinds = import ../core/workload-kinds.nix { inherit lib; };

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
            message = "container '${c.name or "unnamed"}' has no ${what}. Set resources.${section}.${field}.${consequence}";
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
    description = "Every container should set a CPU limit, unless cluster.defaultLimits.cpu is \"none\"";
  };

  hasMemoryLimit = resourceRule {
    section = "limits";
    field = "memory";
    description = "Every container should set a memory limit, unless cluster.defaultLimits.memory is \"none\"";
    consequence = " Without a memory limit, a workload can exhaust the node's memory.";
  };

  hasLivenessProbe = probeRule {
    probe = "livenessProbe";
    description = "Workload containers should have a liveness probe";
  };

  hasReadinessProbe = probeRule {
    probe = "readinessProbe";
    description = "Workload containers should have a readiness probe";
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

  # Normalize pod volumes before checking that each volume has a source. A
  # volume source built from all-null optional fields is still present in
  # `rawManifest`, but normalization strips it before rendering, leaving a
  # sourceless volume that the API server rejects.
  volumeHasSource = {
    description = "Every pod volume must carry a source (emptyDir, configMap, secret, ...)";
    level = "manifest";
    severity = "error";
    tags = [
      "reliability"
      "correctness"
    ];
    appliesTo = { resource, ... }: isWorkload resource;
    check =
      { resource, ... }:
      let
        volumes = resource.spec.template.spec.volumes or [ ];
        rendered =
          let
            n = normalize.normalizeValue volumes;
          in
          if builtins.isList n then n else [ ];
        sourceless = builtins.filter (
          v: builtins.isAttrs v && builtins.attrNames (removeAttrs v [ "name" ]) == [ ]
        ) rendered;
      in
      map (v: {
        message =
          "volume '${v.name or "unnamed"}' has no source, so the Kubernetes "
          + "apiserver will reject this manifest. Give the volume a source "
          + "such as emptyDir, configMap, secret, or persistentVolumeClaim. "
          + "If you did set a source, its value was null or contained only "
          + "nulls, so Kix removed it as unset: write a literal `{ }` for an "
          + "intentionally empty source, or wrap helper output in `kix.keep`.";
      }) sourceless;
  };
}
