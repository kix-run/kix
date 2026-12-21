# Tests for the scorecard rule `reliability.replicasSeparated`: a
# Deployment or StatefulSet at availability `node` or `zone` holds at most
# one replica per node or zone, and a `replicasPerDomain` opt-out is listed
# at `info`. The build refuses the same placement in a managed instance
# ([K3077]), so the tests of what the rule reports call its check directly.

{
  lib,
  mkCluster,
  containerBase,
  multiZone,
  evalFails,
  ...
}:

let
  rule = (import ../../rules { inherit lib; }).reliability.replicasSeparated;
  name = "reliability.replicasSeparated";

  hostKey = "kubernetes.io/hostname";
  zoneKey = "topology.kubernetes.io/zone";
  limit = 2147483647;

  multiNode.cluster.capabilities.multiNode = true;
  atLevel = level: { cluster.availability.default = level; };

  # A package with one Deployment `web`. `podSpec` joins its pod spec and
  # `args` the builder call. `replicas = null` leaves `spec.replicas` out.
  mkWeb =
    {
      replicas ? 3,
      podSpec ? { },
      args ? { },
    }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        {
          root = self.workload;
          workload = scope.mkDeployment (
            {
              name = "web";
              spec = {
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = scope.selectorLabels;
                  spec = {
                    containers = [
                      (
                        {
                          name = "web";
                          image = "example/web:1";
                        }
                        // containerBase
                      )
                    ];
                  }
                  // podSpec;
                };
              }
              // lib.optionalAttrs (replicas != null) { inherit replicas; };
            }
            // args
          );
        };
    };

  # The findings of the rule in a cluster built from `mods` and the
  # instance appns/web of `package`.
  findingsIn =
    mods: package:
    builtins.filter (f: f.rule == name) (
      (mkCluster (mods ++ [ { instances.appns.web = { inherit package; }; } ])).scorecardReport.findings
    );

  # The findings of the rule's check on a Deployment `web` with labels
  # `app = web` and pod spec `podSpec`, on a cluster with one host key.
  checkOn =
    {
      podSpec,
      level ? "node",
      replicas ? 3,
      surge ? null,
    }:
    rule.check {
      resource = {
        kind = "Deployment";
        metadata.name = "web";
        spec = {
          inherit replicas;
          selector.matchLabels.app = "web";
          template = {
            metadata.labels.app = "web";
            spec = podSpec;
          };
        };
      };
      namespaceName = "appns";
      instanceName = "web";
      availability = level;
      replicasPerDomain = null;
      inherit surge;
      topology = {
        inherit hostKey zoneKey;
        failureDomainKeys = [ hostKey ];
      };
    };

  ownSelector.matchLabels.app = "web";
  soft = {
    topologyKey = hostKey;
    maxSkew = 1;
    whenUnsatisfiable = "ScheduleAnyway";
    labelSelector = ownSelector;
  };
  hardWithout = soft // {
    whenUnsatisfiable = "DoNotSchedule";
  };

  # The first finding's message contains `text`, and it is the only one.
  reportsOnly = text: fs: builtins.length fs == 1 && lib.hasInfix text (builtins.head fs).message;
in
{
  # The derived limit at `node` keeps one replica per node.
  replicas-separated-derived-node-passes =
    let
      fs = findingsIn [ multiNode ] (mkWeb { });
    in
    fs == [ ] || throw "derived node: ${builtins.toJSON fs}";

  # The derived limit at `zone` keeps one replica per zone.
  replicas-separated-derived-zone-passes =
    let
      fs = findingsIn [ multiZone ] (mkWeb { });
    in
    fs == [ ] || throw "derived zone: ${builtins.toJSON fs}";

  # An author's `ScheduleAnyway` spread replaces the derived limit, so the
  # rule reports it at its built-in level `error`, and the build refuses it.
  replicas-separated-schedule-anyway-reported =
    let
      fs = checkOn { podSpec.topologySpreadConstraints = [ soft ]; };
      f = builtins.head fs;
    in
    (
      reportsOnly "`ScheduleAnyway`" fs
      && rule.severity == "error"
      && lib.hasInfix "kix.availability.spreadConstraints" f.message
      && lib.hasInfix "instances.appns.web.replicasPerDomain.\"Deployment/web\"" f.message
      && evalFails (mkCluster [
        multiNode
        {
          instances.appns.web.package = mkWeb {
            podSpec.topologySpreadConstraints = [ soft ];
          };
        }
      ])
    )
    || throw "schedule anyway: ${builtins.toJSON fs}";

  # A hard constraint without `minDomains` lets a drain double replicas up.
  replicas-separated-hard-without-min-domains-reported =
    let
      fs = checkOn { podSpec.topologySpreadConstraints = [ hardWithout ]; };
    in
    reportsOnly "omits `minDomains`" fs || throw "no minDomains: ${builtins.toJSON fs}";

  # A limit that counts each revision apart (`matchLabelKeys`) lets a
  # rollout start a new pod beside an old one, unless the Deployment
  # declares a surge.
  replicas-separated-match-label-keys =
    let
      keyed = [
        (
          hardWithout
          // {
            minDomains = limit;
            matchLabelKeys = [ "pod-template-hash" ];
          }
        )
      ];
      plain = checkOn { podSpec.topologySpreadConstraints = keyed; };
      surging = checkOn {
        podSpec.topologySpreadConstraints = keyed;
        surge.reason = "Each pod warms a cache before an old pod stops.";
      };
    in
    (reportsOnly "`matchLabelKeys`" plain && surging == [ ])
    || throw "matchLabelKeys: ${builtins.toJSON { inherit plain surging; }}";

  # Required anti-affinity counts only the namespaces it names, so one that
  # names another namespace keeps nothing apart.
  replicas-separated-anti-affinity-namespaces =
    let
      term =
        extra:
        checkOn {
          podSpec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
            (
              {
                topologyKey = hostKey;
                labelSelector = ownSelector;
              }
              // extra
            )
          ];
        };
      elsewhere = term { namespaces = [ "elsewhere" ]; };
    in
    (
      reportsOnly "does not cover the workload's own namespace" elsewhere
      && term { namespaces = [ "appns" ]; } == [ ]
      && term { namespaceSelector = { }; } == [ ]
    )
    || throw "namespaces: ${builtins.toJSON elsewhere}";

  # A small `minDomains` is reported. Any `minDomains` at or above the limit
  # form passes.
  replicas-separated-min-domains =
    let
      small = checkOn { podSpec.topologySpreadConstraints = [ (hardWithout // { minDomains = 3; }) ]; };
      atLimit = checkOn {
        podSpec.topologySpreadConstraints = [ (hardWithout // { minDomains = limit; }) ];
      };
    in
    (reportsOnly "`minDomains = 3`" small && atLimit == [ ])
    || throw "minDomains: ${builtins.toJSON { inherit small atLimit; }}";

  # Preferred pod anti-affinity is only a preference.
  replicas-separated-preferred-anti-affinity-reported =
    let
      fs = checkOn {
        podSpec.affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
          {
            weight = 100;
            podAffinityTerm = {
              topologyKey = hostKey;
              labelSelector = ownSelector;
            };
          }
        ];
      };
    in
    reportsOnly "only preferred" fs || throw "preferred: ${builtins.toJSON fs}";

  # Required pod anti-affinity on the host key that selects the workload's
  # own pods keeps them apart. One that selects other pods does not.
  replicas-separated-required-anti-affinity =
    let
      required =
        selector:
        checkOn {
          podSpec = {
            topologySpreadConstraints = [ soft ];
            affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
              {
                topologyKey = hostKey;
                labelSelector = selector;
              }
            ];
          };
        };
      own = required ownSelector;
      other = required { matchLabels.app = "db"; };
    in
    (own == [ ] && reportsOnly "does not select every pod of the workload" other)
    || throw "required: ${builtins.toJSON { inherit own other; }}";

  # Nothing at all on the host key is reported.
  replicas-separated-nothing-reported =
    let
      fs = checkOn { podSpec = { }; };
    in
    reportsOnly "no `DoNotSchedule` topology spread constraint" fs
    || throw "nothing: ${builtins.toJSON fs}";

  # A single replica, or availability `pod`, is not checked.
  replicas-separated-unchecked =
    let
      single = findingsIn [ multiNode ] (mkWeb {
        replicas = 1;
        podSpec.topologySpreadConstraints = [ soft ];
      });
      pod = findingsIn [ multiNode (atLevel "pod") ] (mkWeb {
        podSpec.topologySpreadConstraints = [ soft ];
      });
    in
    (single == [ ] && pod == [ ]) || throw "unchecked: ${builtins.toJSON { inherit single pod; }}";

  # A workload with no `spec.replicas` is checked, since an autoscaler may
  # run several replicas.
  replicas-separated-autoscaled-checked =
    let
      fs = checkOn {
        replicas = null;
        podSpec.topologySpreadConstraints = [ soft ];
      };
    in
    reportsOnly "`ScheduleAnyway`" fs || throw "autoscaled: ${builtins.toJSON fs}";

  # A workload that sets `replicasPerDomain` is listed at `info` with its
  # count and reason.
  replicas-separated-per-domain-listed =
    let
      fs = findingsIn [ multiNode ] (mkWeb {
        replicas = 4;
        args.replicasPerDomain = {
          count = 2;
          reason = "Four replicas share two nodes";
        };
      });
      f = builtins.head fs;
    in
    (
      builtins.length fs == 1
      && f.severity == "info"
      && lib.hasInfix "up to 2 replicas per node" f.message
      && lib.hasInfix "Reason: Four replicas share two nodes." f.message
    )
    || throw "replicasPerDomain: ${builtins.toJSON fs}";
}
