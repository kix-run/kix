# Tests for the replicas a node or a zone may hold at availability `node`
# and `zone`: the constraints `core/availability.nix` `spreadConstraints`
# builds, the rollout strategy and PodDisruptionBudget the availability
# plugin derives, `replicasPerDomain` and `surge` on builder calls and on
# the instance, and the checks of `eval/availability.nix`.

{
  lib,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  containerBase,
  baseInstances,
  multiZone,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  avail = import ../../core/availability.nix { inherit lib; };

  # The core and the availability checks loaded so that `kix.fail` returns
  # `{ thrown = <text>; }`, so a test reads the error's id.
  availCaught = helpers.caught ../../core/availability.nix { inherit lib; };
  checksCaught = helpers.loadCaughtFull ../../eval/availability.nix { inherit lib; };
  idsOf =
    result: if result ? thrown then map (e: e.id or null) (helpers.records result.thrown) else [ ];

  hostKey = "kubernetes.io/hostname";
  zoneKey = "topology.kubernetes.io/zone";
  limit = 2147483647;

  # A multi-node cluster whose zones are unknown runs at `node`.
  multiNode.cluster.capabilities.multiNode = true;
  atLevel = level: { cluster.availability.default = level; };

  # A package with one workload `web` of `kind`. `args` joins the builder
  # call, `specExtra` the workload's spec. `replicas = null` leaves
  # `spec.replicas` out.
  mkPlacedPackage =
    {
      kind ? "Deployment",
      replicas ? 3,
      args ? { },
      specExtra ? { },
    }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        {
          root = self.workload;
          workload = (if kind == "Deployment" then scope.mkDeployment else scope.mkStatefulSet) (
            {
              name = "web";
              spec = {
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = scope.selectorLabels;
                  spec.containers = [
                    (
                      {
                        name = "web";
                        image = "example/web:1";
                      }
                      // containerBase
                    )
                  ];
                };
              }
              // lib.optionalAttrs (replicas != null) { inherit replicas; }
              // specExtra;
            }
            // args
          );
        };
    };

  # The cluster `mods` with the instance appns/web of `package`, and
  # `instance` merged into the instance.
  clusterOf =
    mods: package: instance:
    mkCluster (
      mods
      ++ [
        {
          instances.appns.web = {
            inherit package;
          }
          // instance;
        }
      ]
    );

  workloadOf = kind: cluster: byName "web" (ofKind kind (manifests cluster));
  constraintsOf =
    kind: cluster: (workloadOf kind cluster).spec.template.spec.topologySpreadConstraints or [ ];
  constraintAt = key: cs: lib.findFirst (c: c.topologyKey == key) null cs;
  pdbOf = cluster: byName "web" (ofKind "PodDisruptionBudget" (manifests cluster));
  builds = cluster: !(evalFails cluster);

  noSurge = {
    type = "RollingUpdate";
    rollingUpdate = {
      maxSurge = 0;
      maxUnavailable = 1;
    };
  };

  # A sealed workload as the availability checks read it.
  sealedAs =
    {
      kind ? "Deployment",
      replicas ? 3,
      constraints ? [ ],
      strategy ? null,
      replicasPerDomain ? null,
      surge ? null,
      level ? "node",
    }:
    {
      rawManifest = {
        inherit kind;
        metadata.name = "web";
        spec = {
          inherit replicas;
          template.spec.topologySpreadConstraints = constraints;
        }
        // lib.optionalAttrs (strategy != null) { inherit strategy; };
      };
      _build = {
        availability = availabilityAt level { };
        inherit replicasPerDomain surge;
      };
    };
  availabilityAt = level: objectEntries: {
    inherit level objectEntries;
    substrateProblem = null;
    ceiling = null;
    warnings = [ ];
  };
  # The ids of the errors of the availability checks on `resources`.
  checkIds =
    {
      resources,
      level ? "node",
      objectEntries ? { },
      zones ? null,
    }:
    idsOf
      (checksCaught.instanceChecks {
        availability = availabilityAt level objectEntries;
        namespaceName = "appns";
        instanceName = "web";
        allPartResources = resources;
        forwardReachable = _: true;
        inherit zoneKey zones;
      }).guard;
  hostLimit = count: {
    topologyKey = hostKey;
    maxSkew = count;
    whenUnsatisfiable = "DoNotSchedule";
    minDomains = limit;
  };
  zoneLimit = count: hostLimit count // { topologyKey = zoneKey; };
in
{
  # At `node` the host key limits one replica per node, whatever the node
  # count, and counts the pods on every node. On a zoned cluster the zone
  # key stays best effort and leaves out tainted nodes.
  strict-placement-node-limits-hosts =
    let
      hosts = constraintsOf "Deployment" (clusterOf [ multiNode ] (mkPlacedPackage { }) { });
      zoned = constraintsOf "Deployment" (
        clusterOf [ multiZone (atLevel "node") ] (mkPlacedPackage { }) { }
      );
      host = constraintAt hostKey hosts;
      zone = constraintAt zoneKey zoned;
    in
    (
      builtins.length hosts == 1
      && host.maxSkew == 1
      && host.whenUnsatisfiable == "DoNotSchedule"
      && host.minDomains == limit
      && host.nodeTaintsPolicy == "Ignore"
      && host.nodeAffinityPolicy == "Ignore"
      && (constraintAt hostKey zoned).minDomains == limit
      && zone.whenUnsatisfiable == "ScheduleAnyway"
      && zone.maxSkew == 1
      && zone.nodeTaintsPolicy == "Honor"
      && !(zone ? minDomains)
    )
    || throw "node level: ${builtins.toJSON { inherit hosts zoned; }}";

  # At `zone` the zone key limits one replica per zone, and the host key one
  # per node. Both count the pods on cordoned and tainted nodes, so a cordon
  # does not empty a zone's count (`nodeTaintsPolicy = "Honor"` let a
  # replacement join a zone whose other replica sat on a cordoned node).
  strict-placement-zone-limits-zones =
    let
      cs = constraintsOf "Deployment" (clusterOf [ multiZone ] (mkPlacedPackage { }) { });
      zone = constraintAt zoneKey cs;
      host = constraintAt hostKey cs;
      counted = c: c.nodeTaintsPolicy == "Ignore" && c.nodeAffinityPolicy == "Ignore";
    in
    (
      zone.maxSkew == 1
      && zone.whenUnsatisfiable == "DoNotSchedule"
      && zone.minDomains == limit
      && counted zone
      && host.maxSkew == 1
      && host.whenUnsatisfiable == "DoNotSchedule"
      && host.minDomains == limit
      && counted host
    )
    || throw "zone level: ${builtins.toJSON cs}";

  # At `zone` with `replicasPerDomain`, a zone may hold that many replicas,
  # but a node still holds one, and the budget lets a drain take one.
  strict-placement-zone-count-keeps-one-per-node =
    let
      cluster = clusterOf [ multiZone ] (mkPlacedPackage {
        replicas = 6;
        args.replicasPerDomain = {
          count = 2;
          reason = "Six replicas carry peak load across three zones.";
        };
      }) { };
      cs = constraintsOf "Deployment" cluster;
    in
    (
      (constraintAt zoneKey cs).maxSkew == 2
      && (constraintAt hostKey cs).maxSkew == 1
      && (constraintAt hostKey cs).whenUnsatisfiable == "DoNotSchedule"
      && (constraintAt hostKey cs).minDomains == limit
      && (pdbOf cluster).spec.maxUnavailable == 1
    )
    || throw "zone count: ${builtins.toJSON cs}";

  # Below `node` every constraint is best effort and none sets minDomains.
  strict-placement-pod-and-none-are-soft =
    let
      at =
        level:
        constraintsOf "Deployment" (
          clusterOf [ multiZone ] (mkPlacedPackage { }) { availability = level; }
        );
      soft =
        cs: cs != [ ] && builtins.all (c: c.whenUnsatisfiable == "ScheduleAnyway" && !(c ? minDomains)) cs;
    in
    (soft (at "pod") && soft (at "none"))
    || throw "pod and none: ${
      builtins.toJSON [
        (at "pod")
        (at "none")
      ]
    }";

  # A Deployment rolls out one pod short at `node` and `zone`, and its new
  # pods count the old revision's, so a new pod never starts beside a
  # running old one. At `pod` it keeps the Kubernetes default strategy and
  # counts each revision apart.
  strict-placement-deployment-rollout =
    let
      at = mods: workloadOf "Deployment" (clusterOf mods (mkPlacedPackage { }) { });
      node = at [ multiNode ];
      zone = at [ multiZone ];
      pod = at [
        multiZone
        (atLevel "pod")
      ];
      labelKeys = d: map (c: c.matchLabelKeys or null) d.spec.template.spec.topologySpreadConstraints;
    in
    (
      node.spec.strategy == noSurge
      && zone.spec.strategy == noSurge
      && !(pod.spec ? strategy)
      && labelKeys node == [ null ]
      &&
        labelKeys zone == [
          null
          null
        ]
      && builtins.all (k: k == [ "pod-template-hash" ]) (labelKeys pod)
    )
    || throw "deployment rollout: ${
      builtins.toJSON [
        node.spec
        zone.spec
        pod.spec
      ]
    }";

  # A StatefulSet replaces a pod after it stops the old one, so it gets
  # neither matchLabelKeys nor a strategy.
  strict-placement-statefulset-has-neither =
    let
      sts = workloadOf "StatefulSet" (
        clusterOf [ multiNode ] (mkPlacedPackage { kind = "StatefulSet"; }) { }
      );
      cs = sts.spec.template.spec.topologySpreadConstraints;
    in
    (
      builtins.length cs == 1
      && (builtins.head cs).minDomains == limit
      && !((builtins.head cs) ? matchLabelKeys)
      && !(sts.spec ? strategy)
      && !(sts.spec ? updateStrategy)
    )
    || throw "statefulset: ${builtins.toJSON sts.spec}";

  # The constraints do not depend on the replica count, so scaling leaves
  # the pod template, and so the pods, as they are.
  strict-placement-replicas-leave-template-alone =
    let
      templateAt =
        replicas:
        (workloadOf "Deployment" (clusterOf [ multiNode ] (mkPlacedPackage { inherit replicas; }) { }))
        .spec.template;
    in
    templateAt 3 == templateAt 5 || throw "template moved with replicas";

  # A workload whose replicas an autoscaler sets gets the limit and a
  # budget. One replica gets neither, and below `node` an autoscaled
  # workload gets neither.
  strict-placement-autoscaled-gets-limit-and-budget =
    let
      autoscaled = clusterOf [ multiNode ] (mkPlacedPackage { replicas = null; }) { };
      one = clusterOf [ multiNode ] (mkPlacedPackage { replicas = 1; }) { };
      podLevel = clusterOf [ multiNode ] (mkPlacedPackage { replicas = null; }) { availability = "pod"; };
    in
    (
      (constraintAt hostKey (constraintsOf "Deployment" autoscaled)).minDomains == limit
      && (pdbOf autoscaled).spec.maxUnavailable == 1
      && constraintsOf "Deployment" one == [ ]
      && pdbOf one == null
      && constraintsOf "Deployment" podLevel == [ ]
      && pdbOf podLevel == null
    )
    || throw "autoscaled: ${builtins.toJSON (workloadOf "Deployment" autoscaled).spec}";

  # `replicasPerDomain` raises the limit and the budget together. The
  # instance's entry wins over the builder's, and below `node` it does
  # nothing.
  strict-placement-replicas-per-domain =
    let
      three = {
        count = 3;
        reason = "Each replica holds a cache that the others rebuild.";
      };
      package = mkPlacedPackage {
        replicas = 6;
        args.replicasPerDomain = three;
      };
      byBuilder = clusterOf [ multiNode ] package { };
      byInstance = clusterOf [ multiNode ] package {
        replicasPerDomain."Deployment/web" = three // {
          count = 2;
        };
      };
      podLevel = clusterOf [ multiNode ] package { availability = "pod"; };
      skewOf = c: (constraintAt hostKey (constraintsOf "Deployment" c)).maxSkew;
    in
    (
      skewOf byBuilder == 3
      && (pdbOf byBuilder).spec.maxUnavailable == 3
      && skewOf byInstance == 2
      && (pdbOf byInstance).spec.maxUnavailable == 2
      && skewOf podLevel == 1
      && (pdbOf podLevel).spec.maxUnavailable == 1
      && builds (
        clusterOf [ multiNode ] (mkPlacedPackage {
          kind = "StatefulSet";
          args.replicasPerDomain = three // {
            count = 2;
          };
        }) { }
      )
    )
    || throw "replicasPerDomain: ${
      builtins.toJSON (
        map skewOf [
          byBuilder
          byInstance
          podLevel
        ]
      )
    }";

  # A malformed `replicasPerDomain` is refused with the id of its record,
  # on a builder call, on the instance, and from the helper.
  strict-placement-replicas-per-domain-form =
    let
      check =
        value:
        idsOf (
          availCaught.checkReplicasPerDomain {
            inherit value;
            what = "replicasPerDomain";
          }
        );
      withArg = value: clusterOf [ multiNode ] (mkPlacedPackage { args.replicasPerDomain = value; }) { };
      withEntry =
        value:
        clusterOf [ multiNode ] (mkPlacedPackage { }) { replicasPerDomain."Deployment/web" = value; };
    in
    (
      check {
        count = 1;
        reason = "x";
      } == [ "K5726" ]
      &&
        check {
          count = "2";
          reason = "x";
        } == [ "K5726" ]
      && check 2 == [ "K5726" ]
      &&
        check {
          count = 2;
          reason = "x";
          extra = true;
        } == [ "K5726" ]
      && check { count = 2; } == [ "K4173" ]
      &&
        check {
          count = 2;
          reason = 1;
        } == [ "K4173" ]
      && evalFails (withArg {
        count = 1;
        reason = "x";
      })
      && evalFails (withArg {
        count = 2;
      })
      && evalFails (withEntry {
        count = 1;
        reason = "x";
      })
      && evalFails (withEntry {
        count = 2;
      })
      # At `pod` no constraint reads the entry, and it is still checked.
      && evalFails (
        clusterOf [ multiNode ] (mkPlacedPackage { }) {
          availability = "pod";
          replicasPerDomain."Deployment/web" = {
            count = 2;
          };
        }
      )
    )
    || throw "replicasPerDomain form";

  # An instance entry must name a Deployment or StatefulSet of the
  # instance, and a count must stay below the replica count.
  strict-placement-replicas-per-domain-refusals =
    let
      two = {
        count = 2;
        reason = "x";
      };
    in
    (
      evalFails (
        clusterOf [ multiNode ] (mkPlacedPackage { }) { replicasPerDomain."Deployment/other" = two; }
      )
      && evalFails (
        clusterOf [ multiNode ] (mkPlacedPackage { }) { replicasPerDomain."StatefulSet/web" = two; }
      )
      && evalFails (
        clusterOf [ multiNode ] (mkPlacedPackage { }) { surge."Deployment/other".reason = "x"; }
      )
      && evalFails (
        clusterOf [ multiNode ] (mkPlacedPackage { replicas = 2; }) {
          replicasPerDomain."Deployment/web" = two;
        }
      )
      &&
        checkIds {
          resources = [ (sealedAs { }) ];
          objectEntries.replicasPerDomain."Deployment/other" = two;
        } == [ "K7981" ]
      &&
        checkIds {
          resources = [ (sealedAs { kind = "StatefulSet"; }) ];
          objectEntries.surge."StatefulSet/web".reason = "x";
        } == [ "K7981" ]
      &&
        checkIds {
          resources = [
            (sealedAs {
              replicas = 3;
              replicasPerDomain = {
                count = 3;
                reason = "x";
              };
            })
          ];
        } == [ "K9194" ]
      # Below `node` the count has no effect, so it is not checked.
      &&
        checkIds {
          level = "pod";
          resources = [
            (sealedAs {
              replicas = 3;
              replicasPerDomain = {
                count = 3;
                reason = "x";
              };
              level = "pod";
            })
          ];
        } == [ ]
    )
    || throw "replicasPerDomain refusals";

  # Only a Deployment or a StatefulSet takes `replicasPerDomain`, and only
  # a Deployment takes `surge`.
  strict-placement-builder-arguments-by-kind =
    let
      daemonSet = {
        meta.version = "test";
        build =
          { self, scope, ... }:
          {
            root = self.ds;
            ds = scope.mkDaemonSet {
              name = "agent";
              replicasPerDomain = {
                count = 2;
                reason = "x";
              };
              spec = {
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = scope.selectorLabels;
                  spec.containers = [
                    (
                      {
                        name = "agent";
                        image = "example/agent:1";
                      }
                      // containerBase
                    )
                  ];
                };
              };
            };
          };
      };
    in
    (
      evalFails (clusterOf [ multiNode ] daemonSet { })
      && evalFails (
        clusterOf [ multiNode ] (mkPlacedPackage {
          kind = "StatefulSet";
          args.surge.reason = "x";
        }) { }
      )
    )
    || throw "builder arguments by kind";

  # A Deployment whose strategy can surge needs a reason at `node` and
  # `zone`. A strategy that cannot surge needs none.
  strict-placement-surge =
    let
      at =
        strategy: args: instance:
        clusterOf [ multiNode ] (mkPlacedPackage {
          specExtra.strategy = strategy;
          inherit args;
        }) instance;
      surging = {
        type = "RollingUpdate";
        rollingUpdate.maxSurge = 1;
      };
      reason.reason = "Each pod needs a warm cache before an old pod stops.";
    in
    (
      evalFails (at surging { } { })
      && evalFails (at { type = "RollingUpdate"; } { } { })
      && evalFails (at { rollingUpdate.maxUnavailable = 1; } { } { })
      && builds (at surging { surge = reason; } { })
      && (workloadOf "Deployment" (at surging { surge = reason; } { })).spec.strategy == surging
      && builds (at surging { } { surge."Deployment/web" = reason; })
      && builds (at { type = "Recreate"; } { } { })
      && builds (at { rollingUpdate.maxSurge = 0; } { } { })
      && builds (at { rollingUpdate.maxSurge = "0%"; } { } { })
      && builds (at surging { } { availability = "pod"; })
      && evalFails (at surging { surge.reason = 1; } { })
      &&
        checkIds {
          resources = [
            (sealedAs {
              constraints = [ (hostLimit 1) ];
              strategy = surging;
            })
          ];
        } == [ "K1335" ]
      &&
        checkIds {
          resources = [
            (sealedAs {
              constraints = [ (hostLimit 1) ];
              strategy = surging;
              surge = reason;
            })
          ];
        } == [ ]
      &&
        idsOf (
          availCaught.checkSurge {
            value = { };
            what = "surge";
          }
        ) == [ "K1335" ]
    )
    || throw "surge";

  # At `zone` the zones must hold every replica under the limit.
  strict-placement-zone-fit =
    let
      five = mkPlacedPackage { replicas = 5; };
      two = {
        count = 2;
        reason = "Two replicas fit in one zone.";
      };
    in
    (
      evalFails (clusterOf [ multiZone ] five { })
      && builds (clusterOf [ multiZone ] five { replicasPerDomain."Deployment/web" = two; })
      && builds (clusterOf [ multiZone (atLevel "node") ] five { })
      &&
        checkIds {
          level = "zone";
          zones = [
            "a"
            "b"
            "c"
          ];
          resources = [
            (sealedAs {
              replicas = 5;
              level = "zone";
              constraints = [ (zoneLimit 1) ];
              strategy = noSurge;
            })
          ];
        } == [ "K1040" ]
      &&
        checkIds {
          level = "zone";
          zones = [
            "a"
            "b"
            "c"
          ];
          resources = [
            (sealedAs {
              replicas = 5;
              level = "zone";
              constraints = [ (zoneLimit 2) ];
              strategy = noSurge;
            })
          ];
        } == [ ]
    )
    || throw "zone fit";

  # The helper packages call for operator operands takes the kind,
  # `replicasPerDomain`, and `surge`. A Deployment counts revisions apart
  # only when it may surge.
  strict-placement-spread-constraints-helper =
    let
      topology = {
        inherit zoneKey hostKey;
        failureDomainKeys = [ hostKey ];
      };
      selector.app = "web";
      plain = kixlib.availability.spreadConstraints {
        level = "node";
        inherit selector topology;
      };
      deployment = kixlib.availability.spreadConstraints {
        level = "node";
        kind = "Deployment";
        inherit selector topology;
      };
      surging = kixlib.availability.spreadConstraints {
        level = "node";
        kind = "Deployment";
        surge.reason = "x";
        inherit selector topology;
      };
      perDomain =
        level:
        kixlib.availability.spreadConstraints {
          inherit level selector topology;
          replicasPerDomain = {
            count = 2;
            reason = "x";
          };
        };
    in
    (
      plain == [
        {
          topologyKey = hostKey;
          maxSkew = 1;
          whenUnsatisfiable = "DoNotSchedule";
          minDomains = limit;
          nodeTaintsPolicy = "Ignore";
          nodeAffinityPolicy = "Ignore";
          labelSelector.matchLabels = selector;
        }
      ]
      && deployment == plain
      && (builtins.head surging).matchLabelKeys == [ "pod-template-hash" ]
      && (builtins.head (perDomain "node")).maxSkew == 2
      && (builtins.head (perDomain "pod")).maxSkew == 1
      # A cluster without the zone key places a `zone` set one per node.
      &&
        kixlib.availability.spreadConstraints {
          level = "zone";
          inherit selector topology;
        } == plain
    )
    || throw "spreadConstraints: ${
      builtins.toJSON [
        plain
        deployment
      ]
    }";

  # A workload interceptor may return workload `spec` fields, which the
  # workload's own fields override, and may not return pod fields there.
  strict-placement-interceptor-spec =
    let
      withHook =
        spec: specExtra:
        mkCluster [
          baseInstances
          { hooks.workloadInterceptors.probe = _ctx: { inherit spec; }; }
          {
            instances.appns.web = {
              package = mkPlacedPackage { inherit specExtra; };
              availability = "pod";
            };
          }
        ];
      d = workloadOf "Deployment" (
        withHook {
          minReadySeconds = 5;
          revisionHistoryLimit = 2;
        } { revisionHistoryLimit = 4; }
      );
    in
    (
      d.spec.minReadySeconds == 5
      && d.spec.revisionHistoryLimit == 4
      && evalFails (withHook { template = { }; } { })
      && evalFails (withHook { selector = { }; } { })
    )
    || throw "interceptor spec: ${builtins.toJSON d.spec}";

  # `zone` needs two or more declared zones, whatever else the cluster
  # declares: without them there is no zone key to limit.
  strict-placement-zone-needs-declared-zones =
    let
      problemOf =
        capabilities:
        (avail.resolve {
          inherit capabilities;
          clusterDefault = "zone";
          where = "appns/web";
        }).substrateProblem;
      idOf = capabilities: (problemOf capabilities).id or null;
    in
    (
      idOf { multiNode = true; } == "K8462"
      && idOf { availabilityZones = [ ]; } == "K8462"
      &&
        idOf {
          multiNode = true;
          availabilityZones = [ "a" ];
        } == "K8462"
      &&
        problemOf {
          multiNode = true;
          availabilityZones = [
            "a"
            "b"
          ];
        } == null
      && evalFails (clusterOf [ multiNode (atLevel "zone") ] (mkPlacedPackage { }) { })
      && evalFails (clusterOf [ multiNode ] (mkPlacedPackage { }) { availability = "zone"; })
      && builds (clusterOf [ multiZone ] (mkPlacedPackage { }) { })
    )
    || throw "zone without zones";
}
