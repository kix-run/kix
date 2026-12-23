# Tests for kix/packages/experimental/caddy: the default image is the
# official one, `replicas` sets the Deployment's replicas, the Caddyfile
# comes from the required `caddyfile` dependency, and a `storage` dependency
# backs /data, and a rollout surges only below availability `node`. Caddy
# runs in namespace `edge`.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  storageClassImport,
  ...
}:

let
  caddyPackage = import ../../../packages/experimental/caddy;
  secretPackage = import ../../../packages/stable/secret;
  pvcPackage = import ../../../packages/stable/persistent-volume-claim;

  # `extra` adds instances to namespace `edge`.
  clusterWith =
    {
      config ? { },
      extra ? { },
      availability ? null,
      cluster ? { },
    }:
    mkCluster [
      { inherit cluster; }
      {
        # The cluster serves the HorizontalPodAutoscaler's metrics and the
        # LoadBalancer Service.
        cluster.roles = lib.genAttrs [ "metricsApi" "loadBalancer" ] (_: {
          binding = "exclusive";
          provider = "test";
        });
        instances.edge = {
          caddy = {
            package = caddyPackage;
            inherit config availability;
          };
        }
        // extra;
      }
    ];

  caddyfileSecret = {
    caddy-config = {
      package = secretPackage;
      aliases = [ "caddyfile" ];
      config.stringData.Caddyfile = ":8080 {\n  respond /healthz 200\n}\n";
    };
  };

  storage = {
    storage = {
      package = pvcPackage;
      config = {
        size = "1Gi";
        storageClassName = "standard";
      };
    };
    standard-class = storageClassImport "standard";
  };

  deploymentOf = cluster: byName "caddy" (ofKind "Deployment" (manifests cluster));
  podOf = cluster: (deploymentOf cluster).spec.template.spec;
  containerOf = cluster: builtins.head (podOf cluster).containers;
  volumeOf =
    cluster: name: builtins.head (builtins.filter (v: v.name == name) (podOf cluster).volumes);
  mountsOf = cluster: map (m: m.mountPath) (containerOf cluster).volumeMounts;
  warningsOf = cluster: map (w: w.message) cluster.instances.edge.caddy._diagnostics.warnings;
in
{
  caddy-default-image =
    let
      image =
        (containerOf (clusterWith {
          extra = caddyfileSecret;
        })).image;
    in
    lib.hasPrefix "docker.io/library/caddy:2.11.9@sha256:" image || throw "caddy image: ${image}";

  # `replicas` sets the Deployment's replicas, and a cluster without the
  # `caddyfile` dependency fails.
  caddy-replicas =
    (deploymentOf (clusterWith {
      config.replicas = 4;
      extra = caddyfileSecret;
    })).spec.replicas == 4
    && evalFails (clusterWith {
      config.replicas = 0;
      extra = caddyfileSecret;
    })
    && evalFails (clusterWith { })
    || throw "caddy replicas";

  # The dependency's Secret is mounted as /etc/caddy, a change rolls the
  # pods, and nothing warns.
  caddy-caddyfile-dependency =
    let
      cluster = clusterWith { extra = caddyfileSecret; };
      secretName = (volumeOf cluster "caddy-config").secret.secretName;
      noKey = clusterWith {
        extra.caddy-config = caddyfileSecret.caddy-config // {
          config.stringData.other = "x";
        };
      };
    in
    (
      builtins.elem "/etc/caddy" (mountsOf cluster)
      && !(builtins.elem "/etc/caddy/Caddyfile" (mountsOf cluster))
      && byName secretName (ofKind "Secret" (manifests cluster)) != null
      && (deploymentOf cluster).spec.template.metadata.annotations ? "checksum/caddyfile"
      && warningsOf cluster == [ ]
      && evalFails noKey
    )
    || throw "caddy caddyfile: ${
      builtins.toJSON {
        mounts = mountsOf cluster;
        warnings = warningsOf cluster;
      }
    }";

  # /data is an emptyDir by default and the claim with `storage`.
  caddy-storage-dependency =
    let
      withStorage = clusterWith { extra = caddyfileSecret // storage; };
      without = clusterWith { extra = caddyfileSecret; };
    in
    (
      (volumeOf withStorage "data").persistentVolumeClaim.claimName == "storage"
      && builtins.elem "/data" (mountsOf withStorage)
      && (volumeOf without "data") ? emptyDir
    )
    || throw "caddy storage: ${builtins.toJSON (volumeOf withStorage "data")}";

  # Below `node` a surge pod keeps the one replica serving. At `node` the
  # package sets no strategy, and Kix's default replaces one pod at a time.
  caddy-surges-only-below-node =
    let
      strategyAt =
        availability:
        (deploymentOf (clusterWith {
          inherit availability;
          extra = caddyfileSecret;
        })).spec.strategy;
      none = strategyAt "none";
      node = strategyAt "node";
    in
    (none.rollingUpdate.maxSurge == 1 && node.rollingUpdate.maxSurge == 0)
    || throw "caddy strategy: ${builtins.toJSON { inherit none node; }}";

  # At `zone`, each zone holds one replica, so the autoscaler's default
  # maximum is the number of zones.
  caddy-autoscaler-maximum-follows-the-zones =
    let
      maximumAt =
        availability: config:
        (byName "caddy" (
          ofKind "HorizontalPodAutoscaler" (
            manifests (clusterWith {
              inherit availability config;
              extra = caddyfileSecret;
              cluster.capabilities = {
                multiNode = true;
                availabilityZones = [
                  "a"
                  "b"
                  "c"
                ];
              };
            })
          )
        )).spec.maxReplicas;
      got = {
        zone = maximumAt "zone" { };
        node = maximumAt "node" { };
        set = maximumAt "node" { hpa.maxReplicas = 4; };
      };
    in
    got == {
      zone = 3;
      node = 10;
      set = 4;
    }
    || throw "caddy maxReplicas: ${builtins.toJSON got}";
}
