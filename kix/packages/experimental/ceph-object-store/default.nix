# ceph-object-store: an S3 endpoint on a ceph-cluster (CephObjectStore), run
# by Ceph's object gateway (RGW).
#
# Minimal instance, in the namespace of the ceph-cluster:
#
#   instances.ceph.objects.package = packages.experimental.ceph-object-store;
#
# Applications do not depend on this package. They depend on a
# ceph-object-bucket in their own namespace, which gives them one bucket and
# one key and answers the `s3Bucket` contract.
#
# The gateway serves S3 over HTTP inside the cluster, at the Service
# rook-ceph-rgw-<instance>. Buckets are addressed by path. The connections
# between the gateway and Ceph are encrypted by `encryptConnections` of
# ceph-cluster; those between applications and the gateway are not.
#
# Gateways: 1 at availability "none" and 2 above it, on separate nodes
# ("node") or zones ("zone"). Rook creates their PodDisruptionBudget and
# replaces one at a time. Before the first start, Rook runs a Job with the
# Ceph image and creates the pools. On a slow cluster that can pass the five
# minutes that `kix deploy` waits for the CephObjectStore, so pass
# `--timeout 30m` there.
#
# Copies: as in ceph-block-pool, for objects and metadata alike.
#
# Renaming the instance makes a new, empty object store with another address.
# Existing buckets stay in the old one.
#
# Placement groups: Ceph splits the data pool further as it fills, and moves
# data each time. For a store that will hold most of the cluster's data, set
# `poolParameters.bulk = "true"` to split it from the start. Do this with six
# or more disks: on three, with a file system and a block pool beside it, Ceph
# then reports TOO_MANY_PGS (296 placement groups per disk, 250 allowed).
#
# What deleting destroys: when the instance is gone and a deploy runs with
# `--prune`, Kix deletes the CephObjectStore. Rook holds the deletion while
# buckets or users exist, but skips that check when it cannot set up its
# connection to the gateway's admin API. `preservePoolsOnDelete`, which this
# package always sets, then keeps the pools with the objects in Ceph. Rook
# still deletes the realm, so bringing the store back is manual work.
#
# Dependencies:
#   cephCluster       in the same namespace.
#   rookCephOperator  the operator calls the gateway's admin API, and this
#                     package opens the network path.
#
# Privileges: the gateway pods mount the ceph-cluster's `dataDirHostPath` for
# logs and crash reports. The instance approves it in `approve.createdPods`.
#
# Alerts: none here. Ceph's health does not report a missing gateway. The
# rule KubeDeploymentReplicasMismatch of prometheus-default-rules fires for
# its Deployment.
#
# Limits: no TLS on the gateway, no route from outside the cluster, no
# erasure coding, no multisite replication, no bucket notifications, and no
# object bucket claims.
#
# `out`:
#   out.url, out.host, out.port  the S3 endpoint.
#   out.region                   "us-east-1". The gateway does not check the
#                                region in a request's signature, and
#                                clients need one.
#   out.store                    the CephObjectStore's name.
#   out.crds                     the Rook definitions, for ceph-object-bucket.
#
# root = the CephObjectStore.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;
  pools = import ../ceph-cluster/pools.nix {
    inherit
      scope
      lib
      kix
      availability
      ;
  };

  servicePort = 80;
  # The port the gateway listens on in its pod
  # (rgwPortInternalPort in pkg/operator/ceph/object/config.go upstream).
  podPort = 8080;

  locked =
    map
      (path: {
        path = [ path ];
        use = "copies";
      })
      [
        "metadataPool"
        "dataPool"
      ]
    ++ [
      [ "preservePoolsOnDelete" ]
      [ "sharedPools" ]
      [ "zone" ]
      [
        "gateway"
        "port"
      ]
      [
        "gateway"
        "securePort"
      ]
      [
        "gateway"
        "hostNetwork"
      ]
      [
        "gateway"
        "externalRgwEndpoints"
      ]
      {
        path = [
          "gateway"
          "instances"
        ];
        use = "gateways.count";
      }
      {
        path = [
          "gateway"
          "resources"
        ];
        use = "gateways.resources";
      }
    ]
    ++ lib.optional (kix.availability.atLeast "node" availability) [
      "gateway"
      "placement"
      "topologySpreadConstraints"
    ];
in
{
  meta = {
    name = "ceph-object-store";
    description = "S3 object store on a Ceph cluster, served by Ceph's object gateway";
    owner = "platform";
    defaultAliases = [ "cephObjectStore" ];
    lifecycle = "stateful";
  };

  assertions =
    { config, clusterConfig, ... }:
    pools.assertions config
    ++ [
      (pools.podsFit {
        inherit clusterConfig;
        option = "gateways.count";
        pods = config.gateways.count;
        what = "gateways";
      })
      {
        # objectStoreNameMaxLen in pkg/apis/ceph.rook.io/v1/object.go.
        assertion = builtins.stringLength name <= 38;
        message = "the instance name \"${name}\" has ${toString (builtins.stringLength name)} characters. Rook allows 38 for an object store, because it names pools and Services after it. Rename the instance.";
      }
      {
        assertion = !(kix.availability.atLeast "pod" availability && config.gateways.count < 2);
        option = "gateways.count";
        message = "`gateways.count` is 1, and this instance has availability \"${availability}\". S3 requests fail while the only gateway restarts. Set `gateways.count` to at least 2, or set `availability = \"none\"`.";
      }
    ];

  options = pools.options // {
    gateways = {
      count = lib.mkOption {
        type = lib.types.ints.positive;
        default = kix.availability.pick availability {
          none = 1;
          pod = 2;
          node = 2;
          zone = 2;
        };
        defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 2; node = 2; zone = 2; }";
        description = "Object gateway pods. All of them serve requests.";
      };
      # Values of Rook's Helm chart.
      resources = kix.options.resources {
        requests = {
          cpu = "1";
          memory = "1Gi";
        };
        limits.memory = "2Gi";
      };
    };

    extraSpec = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        gateway.rgwConfig.rgw_enable_usage_log = "true";
      };
      description = "Merged over the CephObjectStore spec. The build refuses the fields that this package sets.";
    };
  };

  build =
    {
      self,
      config,
      clusterConfig,
      cephCluster,
      rookCephOperator,
      ...
    }:
    let
      cluster = pools.use { inherit config cephCluster; };
      operatorScope = scope.forService rookCephOperator;
      podLabels = cluster.podLabels // {
        app = "rook-ceph-rgw";
        rook_object_store = name;
      };
      spread = lib.optionals (config.gateways.count > 1) (
        kix.availability.spreadConstraints {
          level = availability;
          selector = podLabels;
          topology = clusterConfig.cluster.topology;
        }
      );
      placement =
        lib.optionalAttrs (cluster.tolerations != [ ]) { inherit (cluster) tolerations; }
        // lib.optionalAttrs (spread != [ ]) { topologySpreadConstraints = spread; };

      # Read only when the scope has an enforcer (kix.operandPolicy).
      netpol = scope.networkPolicyEnforcer.netpol;
      ports = [
        {
          port = podPort;
          protocol = "TCP";
        }
      ];
      gatewayRule = sourceNamespace: {
        selector = podLabels;
        namespace = ns;
        inherit sourceNamespace ports;
      };
      managerLabels = cluster.podLabels // {
        app = "rook-ceph-mgr";
      };
    in
    {
      store = scope.mkCR cluster.crds.CephObjectStore {
        inherit name;
        requires = [
          cephCluster
        ]
        ++ builtins.filter (r: r != null) [
          self.gatewayIngress
          self.operatorEgress
        ];
        spec = kix.mergeGuarded { inherit scope locked; } {
          metadataPool = pools.metadataPoolSpec { inherit config cluster; };
          dataPool = pools.poolSpec { inherit config cluster; };
          preservePoolsOnDelete = true;
          gateway = {
            port = servicePort;
            instances = config.gateways.count;
            inherit (config.gateways) resources;
          }
          // lib.optionalAttrs (placement != { }) { inherit placement; };
        } config.extraSpec;
      };

      gatewayPods = pools.daemonPods {
        what = "Ceph object gateway";
        inherit cluster;
      };

      # Rook creates the Service.
      service = scope.mkServiceRef {
        name = "rook-ceph-rgw-${name}";
        selector = podLabels;
        ports = [
          {
            name = "http";
            port = servicePort;
            targetPort = podPort;
            protocol = "TCP";
          }
        ];
        requires = [ self.store ];
      };

      # The operator manages users and buckets through the gateway, and the
      # store is Ready only after that works. Consumers get their rules from
      # the ServiceRef.
      gatewayIngress = kix.operandPolicy {
        inherit scope;
        name = "${name}-gateway-ingress";
        operandOf = "ceph.rook.io/CephObjectStore/${name}";
        selector = podLabels;
        ingress = [
          (netpol.mkCallerIngressRule {
            callerSelector = rookCephOperator.out.podSelector;
            callerNamespace = operatorScope.namespaceName;
            inherit ports;
          })
        ]
        # The dashboard's object pages call the gateway from the manager.
        ++ lib.optional (cluster.dashboard != null) (
          netpol.mkCallerIngressRule {
            callerSelector = managerLabels;
            callerNamespace = ns;
            inherit ports;
          }
        );
      };
      operatorEgress = kix.operandPolicy {
        scope = operatorScope;
        name = "${ns}-${name}-gateway-egress";
        operandOf = null;
        selector = rookCephOperator.out.podSelector;
        egress = [ (netpol.mkServiceEgressRule (gatewayRule operatorScope.namespaceName)) ];
      };
      dashboardEgress =
        if cluster.dashboard == null then
          null
        else
          kix.operandPolicy {
            inherit scope;
            name = "${name}-dashboard-egress";
            operandOf = "ceph.rook.io/CephObjectStore/${name}";
            selector = managerLabels;
            egress = [ (netpol.mkServiceEgressRule (gatewayRule ns)) ];
          };

      root = {
        resource = self.store;
        requires = [
          self.service
        ]
        ++ lib.optional (self.dashboardEgress != null) self.dashboardEgress;
        out = {
          host = self.service.out.fqdn;
          inherit (self.service.out) port;
          url = "http://${self.service.out.fqdn}:${toString servicePort}";
          region = "us-east-1";
          store = self.store.out.name;
          inherit (cluster) crds;
        };
      };
    };
}
