# Tests for `kix.availability.operandProblems`, which checks the placement
# a package puts in an operator's custom resource as the build checks the
# workloads Kix renders.

{ lib, kixlib, ... }:

let
  hostKey = "kubernetes.io/hostname";
  zoneKey = "topology.kubernetes.io/zone";
  selector.app = "operand";
  topology = {
    inherit hostKey zoneKey;
    failureDomainKeys = [
      zoneKey
      hostKey
    ];
  };
  zones = [
    "a"
    "b"
    "c"
  ];
  spreadAt =
    level: extra:
    kixlib.availability.spreadConstraints (
      {
        inherit level selector topology;
      }
      // extra
    );

  # The ids of the problems with `replicas` pods placed by `constraints` at
  # `level`. `extra` joins the call.
  ids =
    {
      level ? "node",
      replicas ? 3,
      constraints ? spreadAt level { },
      extra ? { },
    }:
    map (p: p.id) (
      kixlib.availability.operandProblems (
        {
          inherit
            level
            replicas
            topology
            zones
            ;
          what = "The operand StatefulSet";
          option = "extraSpec";
          podSpec.topologySpreadConstraints = constraints;
          podLabels = selector;
          namespace = "app";
        }
        // extra
      )
    );
  surging = {
    type = "RollingUpdate";
    rollingUpdate.maxSurge = 1;
  };
  noSurge = {
    type = "RollingUpdate";
    rollingUpdate = {
      maxSurge = 0;
      maxUnavailable = 1;
    };
  };
in
{
  # The package's own spread passes at every level.
  operand-placement-derived-passes =
    (
      ids { } == [ ]
      && ids { level = "zone"; } == [ ]
      && ids { level = "pod"; } == [ ]
      && ids { replicas = 1; } == [ ]
      &&
        ids {
          extra.strategy = noSurge;
          constraints = spreadAt "node" { kind = "Deployment"; };
        } == [ ]
    )
    || throw "derived placement refused";

  # A user override that empties or loosens the spread is refused.
  operand-placement-override-refused =
    (
      ids { constraints = [ ]; } == [ "K3077" ]
      && ids { constraints = spreadAt "pod" { }; } == [ "K3077" ]
      &&
        ids {
          replicas = null;
          constraints = [ ];
        } == [ "K3077" ]
      &&
        ids {
          level = "pod";
          constraints = [ ];
        } == [ ]
    )
    || throw "override not refused";

  # A Deployment-like rollout that surges is refused at `node` and `zone`.
  operand-placement-surge-refused =
    (
      ids { extra.strategy = surging; } == [ "K1335" ]
      && ids { extra.strategy = { }; } == [ "K1335" ]
      && ids { extra.strategy = noSurge; } == [ ]
      &&
        ids {
          level = "pod";
          extra.strategy = surging;
        } == [ ]
    )
    || throw "surge not refused";

  # More replicas than the declared zones hold is refused at `zone`.
  operand-placement-zone-fit =
    (
      ids {
        level = "zone";
        replicas = 4;
      } == [ "K1040" ]
      &&
        ids {
          level = "zone";
          replicas = 4;
          extra.zones = [
            "a"
            "b"
            "c"
            "d"
          ];
        } == [ ]
      &&
        ids {
          level = "zone";
          replicas = 5;
          constraints = spreadAt "zone" {
            replicasPerDomain = {
              count = 2;
              reason = "Two fit in one zone.";
            };
          };
          extra.replicasPerDomain = {
            count = 2;
            reason = "Two fit in one zone.";
          };
        } == [ ]
      &&
        ids {
          level = "node";
          replicas = 4;
        } == [ ]
    )
    || throw "zone fit";
}
