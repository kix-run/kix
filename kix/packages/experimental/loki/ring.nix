# How the components of a Loki package find each other: one process with
# an in-memory ring, or several pods on a memberlist ring. ../loki/default.nix
# holds the package's documentation.
#
# Several pods gossip over memberlist (port 7946) and dial each other over
# gRPC (port 9095) at the address each registers in its rings, which is the
# pod's IP. Each pod runs every component. The compactor ring picks one pod
# to compact and apply retention (`ringKeyOfLeader` in
# pkg/compactor/compactor.go upstream). The ruler ring shares the rule
# groups among the pods (`ruler.enable_sharding`), so each group runs on
# one pod.
{ lib }:
let
  gossipPort = 7946;
in
{
  inherit gossipPort;

  # Return the `ring` that config.nix's mergeSettings takes.
  # `headlessService` is the Service whose DNS name resolves to every pod,
  # ready or not, and `label` the memberlist cluster label.
  ringFor =
    {
      replicated,
      headlessService,
      label,
    }:
    if !replicated then
      {
        # The components reach each other over gRPC inside the one
        # process. On loopback that traffic never leaves the pod, so
        # network policy has no pod-to-itself rule to allow.
        instanceAddr = "127.0.0.1";
        # No memberlist Service exists to gossip over, and the one pod
        # holds every stream.
        kvstore.store = "inmemory";
        replicationFactor = 1;
        addresses = { };
      }
    else
      {
        # Set from the downward API in the container's env. Loki expands it
        # at start (`-config.expand-env=true`).
        instanceAddr = "\${POD_IP}";
        kvstore.store = "memberlist";
        # A write needs two of the three ingesters that hold its stream, so
        # one pod can be down.
        replicationFactor = 3;
        addresses.memberlist = {
          # `dns+` resolves every address of the name. The Service publishes
          # pods that are not ready, so a starting pod finds its peers.
          join_members = [ "dns+${headlessService.out.fqdn}:${toString gossipPort}" ];
          bind_port = gossipPort;
          # Another Loki the pods can reach, such as one that writes the
          # same bucket during a takeover, keeps its own ring.
          cluster_label = label;
        };
      };

  # Return what several replicas add to config.yaml, as mergeSettings in
  # config.nix takes it, and the `extraArgs` flags they own. One replica
  # adds nothing. `config` is the instance's config.
  configFor =
    { replicated, config }:
    let
      overrides = config.tenants.overrides;
      deletionOverrides = builtins.filter (t: overrides.${t}.limits ? deletion_mode) (
        builtins.attrNames overrides
      );
      reason = "with several replicas each pod keeps its own copy of the delete requests, so a request reaches only the pod that took it.";
    in
    {
      settings = lib.optionalAttrs replicated {
        # Loki's default of 0 never rejoins peers a pod marked dead, so
        # after a network split each pod can stay alone in its ring and
        # refuse every push for want of two live replicas. A headless
        # Service as `join_members` does not prevent it.
        memberlist.rejoin_interval = "1m";
        # Without sharding every pod evaluates every rule, so each alert
        # is sent and each recorded series written once per pod.
        ruler.enable_sharding = true;
        # Every pod runs the compactor module, and each keeps its own copy
        # of the delete requests: it downloads the copy in the bucket once,
        # when its claim has none, and uploads its own every five minutes
        # (pkg/compactor/deletion/delete_requests_db_boltdb.go upstream). A
        # querier filters deleted lines through its own pod's copy
        # (`compactorAddress` in pkg/loki/modules.go). A delete request
        # sent to one pod is therefore filtered by that pod only, and the
        # pod that compacts never deletes it.
        limits_config.deletion_mode = "disabled";
      };
      locked = lib.optionals replicated [
        [
          "ruler"
          "enable_sharding"
        ]
        [
          "limits_config"
          "deletion_mode"
        ]
      ];
      problems = lib.optionals replicated (
        map (t: {
          option = "tenants.overrides";
          message = "tenants.overrides.${builtins.toJSON t}.limits sets deletion_mode, but this instance runs several replicas. With several replicas each pod keeps its own copy of the delete requests, so a delete request reaches only the pod that took it, and the compactor never applies it unless it runs on that pod.";
          fix = "Remove deletion_mode from tenants.overrides.${builtins.toJSON t}.limits. To delete logs through the API, run one replica: set availability = \"none\" on this instance, bind a persistent-volume-claim instance as deps.storage, and delete the StatefulSet just before the deploy.";
        }) deletionOverrides
      );
      flags = lib.optionals replicated [
        {
          names = [
            "-memberlist.join"
            "-memberlist.bind-port"
            "-memberlist.cluster-label"
          ];
          reason = "it overrides the memberlist settings through which this package's pods find each other.";
        }
        {
          names = [ "-ruler.enable-sharding" ];
          reason = "it overrides ruler.enable_sharding, which this package sets so each rule group runs on one pod.";
        }
        {
          names = [
            "-compactor.deletion-mode"
            "-compactor.allow-deletes"
          ];
          inherit reason;
        }
      ];
    };
}
