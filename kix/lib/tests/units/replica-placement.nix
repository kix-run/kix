# Tests for gaps in how the build keeps a set's replicas apart at `node`
# and `zone`: selectors that count too little, scheduling fields that skip
# the spread, replica counts and ceilings that switch the limit off, and
# objects in other instances (autoscalers, claims) that undo it. Each case
# that must fail has a control beside it that differs only in the field
# under test and builds.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  containerBase,
  multiZone,
  storageClassImport,
  ...
}:

let
  multiNode.cluster.capabilities.multiNode = true;
  atLevel = level: { cluster.availability.default = level; };
  builds = cluster: !(evalFails cluster);
  hostKey = "kubernetes.io/hostname";
  zoneKey = "topology.kubernetes.io/zone";
  limit = 2147483647;
  ownLabels = {
    "app.kubernetes.io/name" = "web";
    "app.kubernetes.io/instance" = "web";
  };

  # A package with one workload `web`. `podExtra` joins the pod spec, and
  # so does `podOf self`, `labels` the pod template's labels, `args` the
  # builder call, and `extra scope self` more parts.
  pkg =
    {
      kind ? "Deployment",
      replicas ? 3,
      args ? { },
      podExtra ? { },
      podOf ? (_self: { }),
      labels ? { },
      extra ? (_scope: _self: { }),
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
                  metadata.labels = scope.selectorLabels // labels;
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
                  // podExtra
                  // podOf self;
                };
              }
              // lib.optionalAttrs (replicas != null) { inherit replicas; };
            }
            // args
          );
        }
        // extra scope self;
    };
  clusterOf =
    mods: package:
    mkCluster (
      mods
      ++ [
        {
          instances.appns.web = { inherit package; };
        }
      ]
    );
  atNode = clusterOf [
    multiNode
    (atLevel "node")
  ];
  atZone = clusterOf [
    multiZone
    (atLevel "zone")
  ];

  hostLimitWith =
    selector:
    {
      topologyKey = hostKey;
      maxSkew = 1;
      whenUnsatisfiable = "DoNotSchedule";
      minDomains = limit;
    }
    // selector;
  antiAffinityWith = term: {
    affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
      (
        {
          topologyKey = hostKey;
          labelSelector.matchLabels."app.kubernetes.io/name" = "web";
        }
        // term
      )
    ];
  };

  hpaIn = name: {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        root = self.hpa;
        hpa = scope.mkResource {
          apiVersion = "autoscaling/v2";
          kind = "HorizontalPodAutoscaler";
          inherit name;
          spec = {
            scaleTargetRef = {
              apiVersion = "apps/v1";
              kind = "Deployment";
              name = "web";
            };
            minReplicas = 1;
            maxReplicas = 10;
          };
        };
      };
  };

  # A package whose workload `web` mounts the claim of its `storage`
  # dependency.
  claimUser =
    {
      kind ? "Deployment",
      replicas ? 2,
    }:
    {
      meta.version = "test";
      build =
        {
          self,
          scope,
          kix,
          storage,
          ...
        }:
        {
          root = self.workload;
          workload = (if kind == "Deployment" then scope.mkDeployment else scope.mkStatefulSet) {
            name = "web";
            spec = {
              selector.matchLabels = scope.selectorLabels;
              template = {
                metadata.labels = scope.selectorLabels;
                spec = {
                  volumes = [ ({ name = "d"; } // (kix.mount.pvc storage { mountPath = "/d"; }).source) ];
                  containers = [
                    (
                      {
                        name = "web";
                        image = "example/web:1";
                      }
                      // containerBase
                    )
                  ];
                };
              };
            }
            // lib.optionalAttrs (replicas != null) { inherit replicas; };
          };
        };
    };
in
{
  # An empty labelSelector selects no pod, so the scheduler counts none
  # and the limit holds nothing back.
  replica-placement-empty-selector =
    (
      evalFails (
        atNode (pkg {
          podExtra.topologySpreadConstraints = [ (hostLimitWith { labelSelector = { }; }) ];
        })
      )
      && evalFails (
        atZone (pkg {
          podExtra.topologySpreadConstraints = [
            (
              hostLimitWith { labelSelector = { }; }
              // {
                topologyKey = zoneKey;
                nodeTaintsPolicy = "Ignore";
                nodeAffinityPolicy = "Ignore";
              }
            )
          ];
        })
      )
      && builds (
        atNode (pkg {
          podExtra.topologySpreadConstraints = [ (hostLimitWith { labelSelector.matchLabels = ownLabels; }) ];
        })
      )
    )
    || throw "empty selector";

  # A selector that names a label the workload's own selector does not fix,
  # such as a version, counts one revision only.
  replica-placement-selector-beyond-the-set =
    let
      versioned =
        selector:
        atNode (pkg {
          labels."app.kubernetes.io/version" = "1";
          podExtra.topologySpreadConstraints = [ (hostLimitWith { labelSelector = selector; }) ];
        });
    in
    (
      evalFails (versioned {
        matchLabels = ownLabels // {
          "app.kubernetes.io/version" = "1";
        };
      })
      && evalFails (versioned {
        matchLabels = ownLabels;
        matchExpressions = [
          {
            key = "app.kubernetes.io/component";
            operator = "DoesNotExist";
          }
        ];
      })
      && builds (versioned {
        matchLabels."app.kubernetes.io/name" = "web";
        matchExpressions = [
          {
            key = "app.kubernetes.io/instance";
            operator = "In";
            values = [ "web" ];
          }
        ];
      })
    )
    || throw "selector beyond the set";

  # `mismatchLabelKeys` on an anti-affinity term counts only pods whose
  # labels differ from the new pod's, so siblings do not count.
  replica-placement-mismatch-label-keys =
    (
      evalFails (
        atNode (pkg {
          podExtra = {
            topologySpreadConstraints = [ ];
          }
          // antiAffinityWith { mismatchLabelKeys = [ "app.kubernetes.io/name" ]; };
        })
      )
      && builds (
        atNode (pkg {
          podExtra = {
            topologySpreadConstraints = [ ];
          }
          // antiAffinityWith { };
        })
      )
    )
    || throw "mismatchLabelKeys";

  # Two or more replicas on one claim that mounts on one node: every
  # replica but one waits Pending for good.
  replica-placement-shared-claim =
    let
      on =
        {
          modes,
          level ? "node",
          kind ? "Deployment",
          replicas ? 2,
        }:
        mkCluster [
          multiNode
          (atLevel level)
          {
            instances.appns = {
              web.package = claimUser { inherit kind replicas; };
              storage = {
                package = import ../../../packages/stable/persistent-volume-claim;
                config = {
                  size = "1Gi";
                  storageClassName = "standard";
                  accessModes = modes;
                };
              };
              standard-class = storageClassImport "standard";
            };
          }
        ];
      rwo = [ "ReadWriteOnce" ];
    in
    (
      evalFails (on {
        modes = rwo;
      })
      && evalFails (on {
        modes = [ "ReadWriteOncePod" ];
      })
      && evalFails (on {
        modes = rwo;
        kind = "StatefulSet";
      })
      && evalFails (on {
        modes = rwo;
        replicas = null;
      })
      && builds (on {
        modes = [ "ReadWriteMany" ];
      })
      && builds (on {
        modes = rwo;
        replicas = 1;
      })
      && builds (on {
        modes = rwo;
        level = "pod";
      })
    )
    || throw "shared claim";

  # The caddy package runs one replica, with a reason, when its storage
  # claim is not ReadWriteMany, and two when it is.
  replica-placement-caddy-storage =
    let
      caddyWith =
        {
          modes,
          replicas ? null,
        }:
        mkCluster [
          multiNode
          (atLevel "node")
          {
            cluster.roles = lib.genAttrs [ "metricsApi" "loadBalancer" ] (_: {
              binding = "exclusive";
              provider = "test";
            });
            instances.edge = {
              caddy = {
                package = import ../../../packages/experimental/caddy;
                config = lib.optionalAttrs (replicas != null) { inherit replicas; };
              };
              caddy-config = {
                package = import ../../../packages/stable/secret;
                aliases = [ "caddyfile" ];
                config.stringData.Caddyfile = ":8080 {\n respond /healthz 200\n}\n";
              };
              storage = {
                package = import ../../../packages/stable/persistent-volume-claim;
                config = {
                  size = "1Gi";
                  storageClassName = "standard";
                  accessModes = modes;
                };
              };
              standard-class = storageClassImport "standard";
            };
          }
        ];
      single = manifests (caddyWith {
        modes = [ "ReadWriteOnce" ];
      });
      shared = manifests (caddyWith {
        modes = [ "ReadWriteMany" ];
      });
      deployment = ms: byName "caddy" (ofKind "Deployment" ms);
    in
    (
      (deployment single).spec.replicas == 1
      && (deployment single).spec.strategy.type == "Recreate"
      && ofKind "HorizontalPodAutoscaler" single == [ ]
      && (deployment shared).spec.replicas == 2
      && byName "caddy" (ofKind "PodDisruptionBudget" shared) != null
      && evalFails (caddyWith {
        modes = [ "ReadWriteOnce" ];
        replicas = 2;
      })
    )
    || throw "caddy storage: ${builtins.toJSON (deployment single).spec}";

  # An autoscaler in another instance of the namespace scales the workload
  # too, so a fixed count of one is refused wherever the autoscaler is.
  replica-placement-autoscaler-elsewhere =
    let
      withScaler =
        replicas:
        mkCluster [
          multiNode
          (atLevel "node")
          { instances.appns.web.package = pkg { inherit replicas; }; }
          { instances.appns.scaler.package = hpaIn "web"; }
        ];
    in
    (evalFails (withScaler 1) && builds (withScaler null) && builds (withScaler 2))
    || throw "autoscaler elsewhere: ${
      builtins.toJSON [
        (evalFails (withScaler 1))
        (builds (withScaler null))
        (builds (withScaler 2))
      ]
    }";

  # A replica count that is not a whole number skipped every check.
  replica-placement-fractional-replicas =
    (
      evalFails (
        atNode (pkg {
          replicas = 3.0;
        })
      )
      && evalFails (
        clusterOf [ multiNode (atLevel "pod") ] (pkg {
          replicas = 2.5;
        })
      )
      && builds (
        atNode (pkg {
          replicas = 3;
        })
      )
    )
    || throw "fractional replicas";

  # `nodeName` puts every replica on one node, and another scheduler may
  # not apply the spread.
  replica-placement-scheduler-bypass =
    (
      evalFails (
        atNode (pkg {
          podExtra.nodeName = "n1";
        })
      )
      && evalFails (
        atNode (pkg {
          podExtra.schedulerName = "other";
        })
      )
      && builds (
        atNode (pkg {
          podExtra.schedulerName = "default-scheduler";
        })
      )
      && builds (
        clusterOf [ multiNode (atLevel "pod") ] (pkg {
          podExtra.nodeName = "n1";
        })
      )
      && builds (
        atNode (pkg {
          replicas = 1;
          podExtra.nodeName = "n1";
        })
      )
    )
    || throw "scheduler bypass";

  # A VictoriaMetrics operator spread whose selector says
  # `app.kubernetes.io/component` DoesNotExist selects none of the pods,
  # since the operator sets that label on each of them.
  replica-placement-operator-selector =
    let
      vm =
        selector:
        mkCluster [
          multiNode
          (atLevel "node")
          {
            instances.monitoring = {
              vm-operator.package = import ../../../packages/stable/victoria-metrics-operator;
              vm-cluster = {
                package = import ../../../packages/stable/victoria-metrics-cluster;
                config.extraSpec.vmstorage.topologySpreadConstraints = [
                  {
                    topologyKey = hostKey;
                    maxSkew = 1;
                    whenUnsatisfiable = "DoNotSchedule";
                    minDomains = limit;
                    labelSelector = selector;
                  }
                ];
              };
            };
          }
        ];
      own = {
        "app.kubernetes.io/name" = "vmstorage";
        "app.kubernetes.io/instance" = "vm-cluster";
      };
    in
    (
      evalFails (vm {
        matchLabels = own;
        matchExpressions = [
          {
            key = "app.kubernetes.io/component";
            operator = "DoesNotExist";
          }
        ];
      })
      && builds (vm {
        matchLabels = own;
      })
    )
    || throw "operator selector";

  # A ceiling below `node` on a set of several replicas needs its reason.
  replica-placement-ceiling-reason =
    let
      capped =
        args:
        atNode (pkg {
          inherit args;
        });
      packageCapped =
        reason:
        atNode (
          pkg { }
          // {
            meta = {
              version = "test";
              availability = {
                max = "pod";
              }
              // lib.optionalAttrs (reason != null) { inherit reason; };
            };
          }
        );
    in
    (
      evalFails (capped {
        availability.max = "pod";
      })
      && builds (capped {
        availability = {
          max = "pod";
          reason = "The pods elect a leader through a file on the node.";
        };
      })
      && evalFails (packageCapped null)
      && builds (packageCapped "The pods share a local cache on the node.")
      && builds (
        clusterOf [ multiNode (atLevel "pod") ] (pkg {
          args.availability.max = "pod";
        })
      )
      && builds (
        atNode (pkg {
          replicas = 1;
          args.availability.max = "pod";
        })
      )
    )
    || throw "ceiling reason";
}
