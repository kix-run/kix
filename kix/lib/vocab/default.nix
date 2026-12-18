# Build the `kix` set a package function receives. Each file beside this
# one returns the helpers it defines, and this file is the only place that
# gathers them. `../surface.nix` decides which of them packages see.
{ lib }:
let
  args = import ./args.nix { inherit lib; };
  containerEnv = import ./container-env.nix { inherit lib; };
  exposeModule = import ./expose.nix { inherit lib; };
  keys = import ./keys.nix { inherit lib; };
  markers = import ../core/markers.nix { inherit lib; };
  monitorModule = import ./monitor.nix { inherit lib; };
  mounts = import ./mounts.nix { inherit lib; };
  normalize = import ../core/normalize.nix { inherit lib; };
  quantity = import ./quantity.nix { inherit lib; };
  service = import ./service.nix { inherit lib; };
  image = import ./image.nix { inherit lib; };
  durations = import ./durations.nix { inherit lib; };
  endpoints = import ./endpoints.nix { inherit lib; };
  storageClass = import ./storage-class.nix { inherit lib; };
  snapshotClass = import ./snapshot-class.nix { inherit lib; };
  toleration = import ./toleration.nix { inherit lib; };
  cloudIdentity = import ./cloud-identity.nix { inherit lib; };
  versions = import ../core/version.nix { inherit lib; };
  availability = import ../core/availability.nix { inherit lib; };
  scorecard = import ../scorecard.nix { inherit lib; };
  usageVocab = import ./usage.nix { inherit lib; };
  errors = import ../core/error.nix { inherit lib; };
  registry = import ../rules/registry.nix { inherit lib; };
  surface = import ../surface.nix { inherit lib; };

  # Refuse the names packages could read in an earlier release. The
  # refusals sit outside `surface.nix`, which lists only working names.
  # They are still attributes of the set, so `kix ? mkEnv` is true, and
  # forcing every value of the set throws.
  removed = {
    mkEnv = errors.fail {
      id = "K0603";
      message = "`kix.mkEnv` was removed from packages, so Kix stopped the build. `kix.mkEnv` is now available only in cluster definitions, where it creates instances for an environment.";
      fix = "To build a container's `env` list, replace `kix.mkEnv attrs list` with `kix.mkEnvVars attrs ++ list`.";
    };
  }
  // lib.genAttrs [ "envRefs" "envOrder" "gatewayPathType" ] (
    name:
    errors.fail {
      id = "K0603";
      message = "`kix.${name}` was removed, so Kix stopped the build. It was an internal Kix library function with no public replacement.";
      fix = "Remove the reference to `kix.${name}` from your package.";
    }
  );

  values = {
    inherit (keys) keys keyValues;

    # Build endpoint facts (`core/facts.nix`).
    facts = {
      inherit (import ../core/facts.nix { inherit lib; }) refOnly connect structural;
    };

    inherit image;
    inherit (service) port service;
    inherit (containerEnv) mkEnvVars mergeEnv;
    inherit (import ./merge-guarded.nix { inherit lib; }) mergeGuarded;
    inherit (args) mergeArgs argValues;
    inherit (import ./secret-keys.nix { inherit lib; }) checkSecretKeys;
    inherit (import ./operand-policy.nix { inherit lib; }) operandPolicy;

    # Parse a Kubernetes quantity `q` into millicores when `resource` is
    # "cpu" and into bytes otherwise, rounded down, or return null when `q`
    # is not a valid quantity.
    parseQuantity = quantity.parse;

    inherit (normalize) keep;
    untrackedRef = markers.mkUntrackedRef;
    providedLoadBalancerClass = markers.mkProvidedLoadBalancerClass;

    inherit (mounts) mount withMounts withMountsOn;
    options = import ./options.nix { inherit lib; };
    healthCheck = import ./health-check.nix { inherit lib; };
    inherit (exposeModule) ingress httpRoute expose;
    inherit (monitorModule) monitor alerts reconcileErrorsAlert;

    types = durations.types // {
      # Validate Kubernetes resource quantities (`vocab/quantity.nix`).
      quantity = quantity.type;
      # Define a StorageClass submodule option (`vocab/storage-class.nix`).
      storageClass = storageClass.type;
      # Define a VolumeSnapshotClass submodule option (`vocab/snapshot-class.nix`).
      volumeSnapshotClass = snapshotClass.type;
      # Define a pod toleration submodule option (`vocab/toleration.nix`).
      toleration = toleration.type;
    };
    storage = {
      # Render StorageClasses from `kix.types.storageClass` values and pick the
      # default class for consumers that do not name one (`vocab/storage-class.nix`).
      inherit (storageClass) mkClasses;
      # Check and render a CSI driver's VolumeSnapshotClasses from
      # `kix.types.volumeSnapshotClass` values (`vocab/snapshot-class.nix`).
      inherit (snapshotClass) snapshotClassProblems mkSnapshotClasses;
    };
    # Check `kix.types.toleration` values against the apiserver's rules, and
    # render them for a pod spec (`vocab/toleration.nix`).
    tolerations = {
      inherit (toleration) problems render;
    };
    # The role a workload gets in a cloud: the values a cluster author gives a
    # credentials dependency (`aws`, `gcp`, `azure`), `use` and `useIdentity`,
    # which a package calls on that dependency, `annotationsFor`, and
    # `ambientProblem` (`vocab/cloud-identity.nix`).
    # How a cluster delivers it is the flavor's or a module's business.
    cloudIdentity = {
      inherit (cloudIdentity)
        aws
        gcp
        azure
        use
        useIdentity
        ambientProblem
        annotationsFor
        ;
    };

    # The contracts in `kix/contracts`, by name, with the experimental ones
    # under `contracts.experimental`.
    contracts = import ../../contracts { inherit lib; };
    # Stop evaluation with an error for a person to fix (`core/error.nix`).
    # A `rule` must be a name in the registry of findings.
    fail = errors.failWith (registry.ruleProblem { });
    # The version of this Kix library, such as "0.10.0-rc.8", or null. A
    # package shared by clusters on different Kix versions branches on it.
    version = import ../library-version.nix;
    # Compare version strings such as a cluster's `k8sVersion` or `version`.
    # Both return null when the version is less precise than the bound, and
    # sort a prerelease before its release. `versionOfTag` reads the version a
    # tag names, as `kix.image.version` does for an image.
    versionAtLeast = versions.atLeast;
    versionAtMost = versions.atMost;
    versionOfTag = versions.ofTag;
    # Map availability levels to replica counts, quorums, and topology spread
    # constraints (`core/availability.nix`). Single-replica workloads set a
    # ceiling of "none" via `availability.max` on the builder call or
    # `meta.availability.max` on the package.
    availability = {
      inherit (availability)
        levels
        pick
        atLeast
        rank
        spreadConstraints
        operandProblems
        ;
    };
    # Return the level at which this cluster reports a finding of a scorecard
    # rule, or null when it reports none: the scorecard or the rule is off, or
    # an entry of `scorecard.exceptions` accepts the finding. Packages use this
    # to replace generic scorecard findings with option-specific advice.
    # `instanceName`, `object` ("<Kind>/<name>"), and `container` say where the
    # finding would be, so that an entry of `scorecard.exceptions` for that
    # place counts.
    # A name that an earlier release used for a rule stops evaluation, because
    # null for it would read as a disabled rule.
    scorecard.effectiveSeverity =
      {
        clusterConfig,
        rule,
        namespaceName,
        owner ? null,
        instanceName ? null,
        object ? null,
        container ? null,
      }:
      let
        sc = clusterConfig.scorecard or { };
        path = lib.splitString "." rule;
        ruleDef = lib.attrByPath path null (sc.rules or { });
      in
      if registry.renamed ? ${rule} then
        errors.fail {
          id = "K7580";
          message = "`kix.scorecard.effectiveSeverity` received `rule = \"${rule}\"`, which is now `${registry.renamed.${rule}}`. Kix stopped the build.";
          fix = "Set `rule = \"${registry.renamed.${rule}}\";` in the `kix.scorecard.effectiveSeverity` call.";
        }
      else if !(scorecard.enabled sc) || ruleDef == null then
        null
      else
        let
          resolved = scorecard.resolve {
            settings = sc;
            ruleName = rule;
            rule = ruleDef;
            target = {
              namespace = namespaceName;
              inherit owner object container;
              instance = if instanceName == null then null else "${namespaceName}/${instanceName}";
            };
          };
        in
        if resolved.accepted != null then null else resolved.severity;
    # Build the usage a CRD's `usesAtLeast` returns: one pod's usage from its
    # containers, a usage times a count, and the sum of several usages
    # (`vocab/usage.nix`).
    usage = usageVocab.helpers;
    # Convert Prometheus durations and compute staleness thresholds for scheduled
    # jobs (`vocab/durations.nix`).
    inherit (durations) durations schedules;
    # Parse store URLs and `host[:port]` addresses, and tell a Service host
    # from one outside the cluster (`vocab/endpoints.nix`).
    inherit (endpoints) endpoints;
    pins = import ./pins.nix { inherit lib image; };
  };
in
surface.select {
  audience = "packages";
  inherit values;
}
// removed
