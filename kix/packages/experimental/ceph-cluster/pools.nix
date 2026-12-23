# What ceph-block-pool, ceph-filesystem, and ceph-object-store share: how
# many copies a pool keeps, where they go, and the checks that the
# ceph-cluster can hold them. ceph-cluster reads the first few values too.
{
  scope,
  lib,
  kix,
  availability,
}:

let
  ns = scope.namespaceName;
  pick = kix.availability.pick availability;
  atLeast = level: kix.availability.atLeast level availability;

  # The CRUSH bucket type that keeps the copies apart.
  failureDomain = pick {
    none = "osd";
    pod = "osd";
    node = "host";
    zone = "zone";
  };

  placeOf = {
    osd = "disks or volumes";
    host = "nodes";
    zone = "zones";
  };

  fixedParameters =
    driver: secrets: clusterID:
    {
      inherit clusterID;
    }
    // lib.listToAttrs (
      lib.concatMap (
        { operation, secret }:
        [
          (lib.nameValuePair "csi.storage.k8s.io/${operation}-secret-name" "rook-csi-${driver}-${secret}")
          (lib.nameValuePair "csi.storage.k8s.io/${operation}-secret-namespace" clusterID)
        ]
      ) secrets
    );

  provisionerSecrets = map (operation: {
    inherit operation;
    secret = "provisioner";
  });
  nodeSecrets = map (operation: {
    inherit operation;
    secret = "node";
  });

  # The copies of a pool that does not say.
  defaultCopies = pick {
    none = 1;
    pod = 3;
    node = 3;
    zone = 3;
  };
in
rec {
  inherit failureDomain placeOf defaultCopies;

  # Return cluster.nodes by hostname label, or null when Kix cannot tell
  # which nodes exist: the list is empty, or an autoscaler adds nodes.
  knownNodes =
    clusterConfig:
    let
      nodes = clusterConfig.cluster.nodes;
    in
    if nodes != { } && clusterConfig.cluster.capabilities.nodeAutoscaling != true then
      lib.mapAttrs' (node: v: lib.nameValuePair (v.labels."kubernetes.io/hostname" or node) v) nodes
    else
      null;

  # Return the assertion that `pods` pods of one kind fit, when each needs
  # its own node or zone.
  podsFit =
    {
      clusterConfig,
      option,
      pods,
      what,
    }:
    let
      zones = clusterConfig.cluster.capabilities.availabilityZones;
      known = knownNodes clusterConfig;
      count =
        if availability == "zone" && zones != null then
          builtins.length zones
        else if atLeast "node" && known != null then
          builtins.length (builtins.attrNames known)
        else
          null;
      place = if availability == "zone" then "zone" else "node";
    in
    {
      assertion = count == null || pods <= count;
      inherit option;
      message = "`${option}` asks for ${toString pods} ${what}, and the cluster has ${toString count} ${place}s. At availability \"${availability}\" each one needs its own ${place}, so Kubernetes could not start all of them. Lower `${option}`, or lower `availability` on this instance.";
    };

  options = {
    copies = lib.mkOption {
      type = lib.types.ints.between 1 9;
      default = defaultCopies;
      defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 3; node = 3; zone = 3; }";
      description = "How many copies of the data Ceph keeps, each on its own disk, node, or zone, by the availability level. With 1, the loss of one disk loses data for good.";
    };
    deviceClass = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      example = "ssd";
      description = "Use only disks of this CRUSH device class. Null uses every disk. Kix does not check that enough such disks exist.";
    };
    poolParameters = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        compression_mode = "aggressive";
        target_size_ratio = "0.5";
      };
      description = "Ceph settings for the pool that holds the data (`parameters` of the Rook pool spec). Metadata pools do not get them. The build refuses `size` and `min_size`.";
    };
  };

  # The assertions on the options above.
  assertions = config: [
    {
      assertion = !(atLeast "pod" && config.copies < 3);
      option = "copies";
      message = "`copies` is ${toString config.copies}, and this instance has availability \"${availability}\". With fewer than 3 copies, Ceph can lose data when a second disk fails before the first is replaced.";
      fix = "Set `copies` to 3, or set `availability = \"none\"` on this instance.";
    }
    (
      let
        owned = builtins.filter (k: config.poolParameters ? ${k}) [
          "size"
          "min_size"
        ];
      in
      {
        assertion = owned == [ ];
        option = "poolParameters";
        message = "`poolParameters` sets `${builtins.head owned}`, which would let the pool hold fewer copies than `copies` says. Remove it and set `copies`.";
      }
    )
  ];

  # A Rook pool spec. Rook changes the placement of an existing pool only
  # with `enableCrushUpdates`, so a new availability level moves the copies.
  poolSpec =
    config:
    {
      inherit failureDomain;
      enableCrushUpdates = true;
      replicated = {
        size = config.copies;
        requireSafeReplicaSize = config.copies > 1;
      };
    }
    // lib.optionalAttrs (config.deviceClass != null) { inherit (config) deviceClass; }
    // lib.optionalAttrs (config.poolParameters != { }) { parameters = config.poolParameters; };

  # A pool spec for metadata, which stays small. Settings such as
  # `target_size_ratio` and `bulk` describe the data pool, and would reserve
  # the same share of the cluster for each metadata pool.
  metadataPoolSpec = config: poolSpec (config // { poolParameters = { }; });

  # Return the ceph-cluster's `out`, or fail when it cannot hold this
  # instance's copies.
  use =
    { config, cephCluster }:
    let
      cluster = cephCluster.out;
      clusterNamespace = (scope.forService cephCluster).namespaceName;
      count = cluster.domains.${failureDomain};
      rank = kix.availability.rank;
      problems =
        lib.optional (clusterNamespace != ns) {
          message = "this instance is in the namespace \"${ns}\", and its ceph-cluster is in \"${clusterNamespace}\". Rook reads pools, file systems, and object stores only in the namespace of the Ceph cluster.";
          fix = "Move this instance to `instances.${clusterNamespace}`. Applications in other namespaces can still use its StorageClasses and buckets.";
        }
        ++ lib.optional (rank availability > rank cluster.availability) {
          option = "availability";
          message = "this instance has availability \"${availability}\", and its ceph-cluster has only \"${cluster.availability}\". The data would be unavailable whenever the ceph-cluster is.";
          fix = "Set `availability = \"${availability}\"` on the ceph-cluster too, or lower it on this instance.";
        }
        ++ lib.optional (count != null && count < config.copies) {
          option = "copies";
          message = "`copies` is ${toString config.copies}, and the ceph-cluster has storage on ${toString count} ${placeOf.${failureDomain}}. At availability \"${availability}\" each copy needs its own, so Ceph could not place all copies.";
          fix = "Add storage to the ceph-cluster, or lower `copies` or `availability` on this instance.";
        }
        ++ lib.optional (count == null && failureDomain == "host") {
          option = "availability";
          message = "the ceph-cluster has portable volume sets, and this instance has availability \"node\". Ceph counts each portable volume as its own node, so all copies could be on one node.";
          fix = "Set `availability = \"zone\"` on both instances, or remove `portable` from the volume sets.";
        };
    in
    if !(cluster ? crds.CephBlockPool && cluster ? domains) then
      scope.fail {
        message = "the cephCluster dependency has no out.domains, as with an import. This package reads the cluster's disks and definitions from it.";
        fix = "Wire a managed ceph-cluster instance with deps.cephCluster = ref.${ns}.<instance>.";
      }
    else if problems != [ ] then
      scope.fail problems
    else
      cluster;

  # StorageClass parameters that belong to the package, by driver.
  classParameters = {
    rbd =
      { cluster, pool }:
      fixedParameters "rbd" (
        provisionerSecrets [
          "provisioner"
          "controller-expand"
          "controller-publish"
          "controller-modify"
        ]
        ++ nodeSecrets [
          "node-stage"
          "node-publish"
        ]
      ) cluster.clusterID
      // {
        inherit pool;
        imageFormat = "2";
      };
    cephfs =
      {
        cluster,
        fsName,
        pool,
      }:
      fixedParameters "cephfs" (
        provisionerSecrets [
          "provisioner"
          "controller-expand"
          "controller-publish"
        ]
        ++ nodeSecrets [ "node-stage" ]
      ) cluster.clusterID
      // {
        inherit fsName pool;
      };
  };

  # The StorageClass and VolumeSnapshotClass parts of a package whose
  # volumes come from the driver `type`. `fixed` are its `classParameters`.
  mkVolumeClasses =
    {
      self,
      config,
      clusterConfig,
      cluster,
      snapshotController,
      type,
      fixed,
      requires,
    }:
    let
      classes = config.storageClasses;
      driver = cluster.drivers.${type};
      owned = lib.concatLists (
        lib.mapAttrsToList (
          cls: v:
          map (parameter: { inherit cls parameter; }) (
            builtins.filter (p: fixed ? ${p}) (builtins.attrNames v.parameters)
          )
        ) classes
      );
      used = classes != { } || config.volumeSnapshotClasses != { };
      checked =
        if used && driver == null then
          scope.fail {
            option = "storageClasses";
            message = "the rook-ceph-operator runs no ${type} driver (`csi.${type}.enabled` is false), so no volume of this instance's StorageClasses could be created.";
            fix = "Set `csi.${type}.enabled = true` on the rook-ceph-operator instance, or set `storageClasses = { }` and `volumeSnapshotClasses = { }` here.";
          }
        else if owned != [ ] then
          let
            o = builtins.head owned;
          in
          scope.fail {
            option = "storageClasses.${o.cls}";
            message = "`storageClasses.${o.cls}.parameters` sets `${o.parameter}`, which this package sets from the Ceph cluster. Remove it.";
          }
        else
          driver;
      rendered = kix.storage.mkClasses {
        inherit scope clusterConfig requires;
        optionPath = "storageClasses";
        classes = lib.mapAttrs (_: v: v // { parameters = v.parameters // fixed; }) classes;
        parts = self.classes;
        provisioner = checked;
      };
    in
    {
      inherit (rendered) storageClassName;
      classes = rendered.resources;
      snapshotClasses = kix.storage.mkSnapshotClasses {
        inherit scope snapshotController requires;
        driver = checked;
        classes = lib.mapAttrs (
          _: v:
          v
          // {
            parameters = (v.parameters or { }) // {
              clusterID = cluster.clusterID;
              "csi.storage.k8s.io/snapshotter-secret-name" = "rook-csi-${type}-provisioner";
              "csi.storage.k8s.io/snapshotter-secret-namespace" = cluster.clusterID;
            };
          }
        ) config.volumeSnapshotClasses;
      };
    };

  # Declare the host access of the metadata server and gateway pods.
  daemonPods =
    { what, cluster }:
    scope.createdPods {
      needs = {
        runAsRoot = "${what} pods run a root init container that sets the owner of their directories.";
        hostPath.${cluster.dataDirHostPath} = "${what} pods write logs and crash reports here.";
      };
    };
}
