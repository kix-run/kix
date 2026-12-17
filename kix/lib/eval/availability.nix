# Enforce what an availability level means for an instance and a cluster.
# Packages receive the level as an argument and map it onto replica counts,
# so the level, its ceilings, and these checks belong to the core. The
# availability plugin only derives topology spread and PodDisruptionBudgets.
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
  # the cluster's capabilities cannot offer the instance's level, or when a
  # workload runs more than one replica under a `none` ceiling, including a
  # workload that `partsOverlays` changed. `warnings` holds the instance's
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
    }:
    let
      levelOf = r: (availabilityOf availability r).level;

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
            ++ map overReplicatedMessage overReplicated;
        in
        if problems == [ ] then null else fail problems;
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
