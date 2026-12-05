# Shared helper namespace for cluster definitions, package evaluation, and tests.
# Import this module to include composition, availability, and pin helpers.
{ lib }:
let
  compose = import ./compose.nix { inherit lib; };
  durations = import ./durations.nix { inherit lib; };
  storageClass = import ./storage-class.nix { inherit lib; };
  snapshotClass = import ./snapshot-class.nix { inherit lib; };
  toleration = import ./toleration.nix { inherit lib; };
  cloudIdentity = import ./cloud-identity.nix { inherit lib; };
  versions = import ../core/version.nix { inherit lib; };
  availability = import ../core/availability.nix { inherit lib; };
  scorecard = import ../scorecard.nix { inherit lib; };
  quotaUse = import ./quota-use.nix { inherit lib; };
  errors = import ../core/error.nix { inherit lib; };
in
compose
// {
  types =
    compose.types
    // durations.types
    // {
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
  inherit (errors) fail;
  inherit (compose) options;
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
    if errors.registry.isSplit rule then
      errors.fail {
        id = "K1272";
        message = "`kix.scorecard.effectiveSeverity` received `rule = \"${rule}\"`. ${errors.registry.renamedSentence rule} Kix stopped the build.";
        fix = "Call `kix.scorecard.effectiveSeverity` once for each new rule whose level you need.";
      }
    else if errors.registry.renamed ? ${rule} then
      errors.fail {
        id = "K7580";
        message = "`kix.scorecard.effectiveSeverity` received `rule = \"${rule}\"`, which is now `${
          errors.registry.renamed.${rule}
        }`. Kix stopped the build.";
        fix = "Set `rule = \"${
          errors.registry.renamed.${rule}
        }\";` in the `kix.scorecard.effectiveSeverity` call.";
      }
    else if !(sc.enable or false) || ruleDef == null then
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
  # (`vocab/quota-use.nix`).
  usage = quotaUse.helpers;
  # Convert Prometheus durations and compute staleness thresholds for scheduled
  # jobs (`vocab/durations.nix`).
  inherit (durations) durations schedules;
  pins = import ./pins.nix {
    inherit lib;
    inherit (compose) image;
  };
}
