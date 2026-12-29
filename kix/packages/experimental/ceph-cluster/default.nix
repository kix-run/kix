# ceph-cluster: a Ceph storage cluster run by the Rook operator (CephCluster).
#
# The package renders the CephCluster, the ServiceAccounts and roles its pods
# use in this namespace, and Ceph's own `.mgr` pool. The rook-ceph-operator
# dependency turns the CephCluster into monitors, managers, and one storage
# daemon (OSD) per disk. The cluster offers no storage to applications by
# itself; add ceph-block-pool, ceph-filesystem, or ceph-object-store to its
# namespace.
#
# Minimal instance, at availability "node":
#
#   instances.ceph.ceph-cluster = {
#     package = packages.experimental.ceph-cluster;
#     availability = "node";
#     config.release = "20.2";
#     config.storage.nodes = {
#       node-a.devices = [ "/dev/disk/by-id/nvme-..." ];
#       node-b.devices = [ "/dev/disk/by-id/nvme-..." ];
#       node-c.devices = [ "/dev/disk/by-id/nvme-..." ];
#     };
#     approve.createdPods = { ... };  # the build error lists what to add
#   };
#
# Disks: CEPH TAKES OVER EVERY DISK NAMED HERE. The package has no default
# and no "all disks" setting. Name each node and each disk by a path that
# stays the same after a reboot (`storage.nodes`), or use block volumes from
# an existing StorageClass (`storage.volumeSets`). The build refuses names
# such as /dev/sdb, which can point to another disk after a reboot, and
# refuses Rook's useAllNodes, useAllDevices, and device filters. Rook skips a
# disk that is mounted, holds a file system, or holds an OSD of another
# cluster (getAvailableDevices in pkg/daemon/ceph/osd/daemon.go upstream).
#
# Availability:
#   none  1 monitor, 1 manager. Copies are kept apart by OSD.
#   pod   3 monitors and 2 managers, which may share a node. Copies are kept
#         apart by OSD.
#   node  the same on separate nodes. Needs storage on three nodes. Copies
#         are kept apart by node.
#   zone  one monitor in each of three zones, managers in two zones. Copies
#         are kept apart by zone. Ceph reads each node's zone from the
#         label topology.kubernetes.io/zone.
# Copies: `copies` is 3 at every level, and pools, file systems, and object
# stores follow it. A cluster on one disk therefore builds only with `copies =
# 1` in its definition. Lowering `copies` on a cluster with data makes Ceph
# delete the other copies at once. For this reason a cluster with data cannot
# shrink to one node by editing the definition. Make a new cluster there and
# move the data to it.
#
# Rook creates the PodDisruptionBudgets for monitors, managers, and OSDs and
# follows a node drain with them, so this package renders none.
#
# What deleting destroys:
#   - A disk or node removed from `storage`, or a lower `count`, removes
#     nothing. Rook keeps the OSD running, and starts it again after its
#     Deployment is deleted, for as long as Ceph's label is on the disk. It
#     does not upgrade an OSD whose node is no longer in `storage`. "Remove one
#     disk" in the guide has the steps, and the alert CephOsdNotInStorage
#     reports a removal that nobody finished.
#   - Renaming the instance is safe: the CephCluster is named after the
#     namespace. The namespace is permanent, because it is the cluster's ID in
#     every volume.
#   - Removing the instance deletes nothing until a deploy with `--prune`,
#     and the plan marks the CephCluster `(holds data)`. Such a deploy deletes
#     the pools, file systems, and object stores first. Rook holds their
#     deletion while they have volumes or buckets. The deploy then fails with
#     the name of what is left, and keeps the CephCluster, its daemons, and the
#     CSI drivers. Kubernetes cannot cancel a deletion: to bring a pool back,
#     see "Bring back storage that is being deleted" in the guide. Once nothing
#     is left, Rook deletes the monitors' keys and the claims of
#     `storage.volumeSets`, and what the cluster still held is lost, unless
#     the StorageClass has reclaimPolicy Retain. Data on `storage.nodes` stays
#     on the disks, but reading it needs Rook's disaster recovery guide.
#   - The build refuses `cleanupPolicy`, which makes Rook erase the disks.
#
# Secrets: Ceph generates its own keys (the Secrets rook-ceph-mon,
# rook-ceph-mons-keyring, rook-csi-*, and the OSD encryption keys), and Rook
# has no way to take them from outside. Back up all Secrets and ConfigMaps of
# this namespace, and encrypt the backup. Disaster recovery needs the Secret
# rook-ceph-mon and the ConfigMap rook-ceph-mon-endpoints. With
# `storage.encrypted`, the key of each volume of `storage.volumeSets` is only
# in its own Secret, rook-ceph-osd-encryption-key-<claim>, and without it the
# volume cannot be read. The dashboard password comes from the user
# (`dashboardPassword`).
#
# Dependencies:
#   rookCephOperator              its CRD handles, roles, and namespace.
#   dashboardPassword (optional)  a secret with the key `password`, needed by
#                                 `dashboard.enabled`. Rook reads it by the
#                                 fixed name rook-ceph-dashboard-password.
#   prometheus (optional)         PodMonitors for the manager and the
#                                 per-node exporters, and the alerts.
#
# Privileges: OSD pods and the Jobs that prepare them are privileged, run as
# root, and mount /dev and /run/udev. With `storage.nodes` the prepare Jobs
# also mount the node's / read-only, and encrypted OSDs use the node's IPC
# namespace. The other Ceph pods are not privileged and mount only
# subdirectories of `dataDirHostPath`. The instance approves them in
# `approve.createdPods`.
#
# Node requirements: x86-64 or arm64, Linux 5.11 (msgr2 protocol), and a
# running udev on the storage nodes. Each disk must have no partition table
# or file system. `storage.encrypted` with `storage.nodes` needs the lvm2
# commands in a standard folder of each storage node, such as /usr/sbin. On
# managed clouds use `storage.volumeSets`, because node disks go away with the
# node.
#
# Upgrades: a new version of Kix can bring a new Rook release and a new version
# of Ceph within the series in `release`. It does not change the series. To move
# to a newer series, change `release` in a deploy of its own, after the deploy
# with the new Kix is done and Ceph is healthy. Do not move a cluster with a
# ceph-object-store from Ceph 19.2.9 to 20.2.6, which cannot read the format
# in which 19.2.9 marks the data of copied S3 objects. Copying those objects
# again then fails. Move it to "21.2" instead. To take the two steps of a Kix
# upgrade apart, set `images."<series>"` to the running version first. Rook
# replaces monitors, managers, OSDs, metadata servers, and gateways in that
# order, one at a time. It does not start while Ceph reports HEALTH_ERR, and
# `upgradeOSDRequiresHealthyPGs` makes it wait for full redundancy between
# OSDs. Ceph has no downgrade, but Rook only logs a warning and applies an
# older image. The CephCluster therefore carries the version of Ceph as its
# `dataVersion`, and a deploy or a `kix rollback` to an older one stops with
# `[K3398]`. Fix the problem with a new deploy instead.
#
# Slow deploys: `kix deploy` waits three minutes without progress for the
# CephCluster to become Ready, and five in total. Rook starts and replaces the
# daemons one at a time, so pass `--timeout 30m` for the first deploy and for
# a deploy that changes the version of Ceph or the resources of the daemons.
# Each OSD can hold an upgrade until its data has full redundancy again, so a
# large cluster needs more. A deploy that stops waiting does not stop Rook, and
# running it again continues to wait.
#
# Network policy: Ceph pods reach each other, DNS, and, where Rook's code
# calls it, the API server. The Rook operator, the CSI driver controllers,
# and the cluster's nodes reach the monitors, managers, OSDs, and metadata
# servers. Nodes need this because the kernel mounts volumes from the
# node's network, so any process on a node can open these ports; Ceph's
# keys protect the data.
#
# Alerts, with a prometheus dependency and `metrics.enabled`:
#   CephMetricsMissing (critical)      no manager answers a scrape.
#   CephHealthError (critical)         Ceph reports HEALTH_ERR.
#   CephHealthWarning (warning)        Ceph reports HEALTH_WARN for 30m.
#   CephDataUnavailable (critical)     some data cannot be read or written.
#   CephDataDegraded (warning)         some data has too few copies for 1h.
#   CephOsdFull (critical)             a full OSD blocks all writes.
#   CephOsdNearFull (warning)          an OSD is nearly full.
#   CephOsdDown (warning)              an OSD is down for 15m.
#   CephOsdMissing (warning)           fewer OSDs than disks in `storage`,
#                                      for 30m.
#   CephOsdNotInStorage (warning)      more OSDs than disks in `storage`,
#                                      for 30m.
#   CephSlowOperations (warning)       requests wait over 30s for 15m.
#   CephDaemonCrashed (warning)        a Ceph daemon crashed.
#   CephMonitorQuorumAtRisk (critical) losing one more monitor stops the
#                                      cluster.
# They are written for this package from the metrics of Ceph's prometheus
# module. The rules in the Ceph and Rook repositories come from ceph-mixin,
# which is under the LGPL.
#
# Troubleshooting: the Rook operator's pod has the ceph command:
#   kubectl -n <operator namespace> exec deploy/<operator> -- ceph \
#     -c /var/lib/rook/<namespace>/<namespace>.config status
#
# Limits: no stretch or external clusters, no separate metadata devices, no
# host or Multus network, no KMS options (`extraSpec.security.kms` passes
# through), and no toolbox pod.
#
# `out`:
#   out.clusterID             the cluster's namespace, which the CSI drivers
#                             use as its ID.
#   out.dataDirHostPath       the directory on the nodes that Ceph pods mount.
#   out.crds, out.drivers, out.driverControllerLabels
#                             the operator's values.
#   out.availability          the instance's availability level.
#   out.copies                `copies`, the default of the pools.
#   out.tolerations           `tolerations`, for metadata servers and gateways.
#   out.domains.<type>        how many separate OSDs, hosts, and zones the
#                             storage is sure to have. Null is unknown.
#   out.podLabels             the label all Ceph pods carry.
#   out.dashboard             { host; port; }, or null.
#   out.version               the Ceph version that the image's tag names.
#
# root = the CephCluster. A deploy waits until its phase is Ready, and until
# the .mgr pool is.
#
# When a deploy waits for the CephBlockPool builtin-mgr, or an OSD is
# missing: Rook skips a disk that holds a file system or a partition table,
# and still reports the CephCluster as Ready. The pool stays Progressing when
# too few disks are left to store its copies. When enough are left, only the
# alert CephOsdMissing reports the skipped disk. The reason is in the log of the
# Jobs that prepare the disks, by the kernel's name of the disk:
#   kubectl -n <namespace> logs -l app=rook-ceph-osd-prepare -c provision \
#     --prefix --tail=-1 | grep 'cephosd: skipping'
# Lines with "ceph_bluestore" are disks that this or an older Ceph cluster uses.
# A path that does not exist on the node is in no line. `wipefs --all <path>` on
# the node erases a file system. Give it the path under /dev/disk/by-id, because
# the kernel's name can mean another disk after a reboot. When the command finds
# no pods, the Jobs failed. Restart the operator to run them again and read the
# whole log. Rook looks at the disks again when the CephCluster changes or the
# operator restarts.
#
# Key types: Linux before 7.0 cannot use Ceph's newer key type, aes256k, for
# volumes, so the CSI drivers get keys of the older type. Ceph warns about
# these keys for as long as they are allowed, and the package mutes those
# three warnings (AUTH_INSECURE_CLIENT_KEY_TYPE, AUTH_INSECURE_KEYS_ALLOWED,
# AUTH_INSECURE_KEYS_CREATABLE). `ceph health detail` and the metric
# ceph_health_detail still show them, and every other warning about keys, such
# as AUTH_INSECURE_SERVICE_KEY_TYPE, is not muted. When every node that mounts
# volumes runs Linux 7.0 or later, follow Rook's "CephX Key Rotation" guide and
# set `extraSpec.security.cephx.csi.keyType = "aes256k"`. The package then stops
# muting the three warnings.
#
# One copy: with `copies = 1`, Ceph would warn for as long as a pool has no
# second copy (POOL_NO_REDUNDANCY). The definition says so already, and the package
# mutes this warning, so that CephHealthWarning still reports the next problem.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  ns = scope.namespaceName;

  # Rook runs one Ceph cluster in a namespace and keeps its state by
  # namespace. No name here contains the name of the instance, so renaming the
  # instance updates the same objects and does not start a second cluster.
  clusterName = ns;

  releases = import ./releases.nix;

  # The Rook release whose CephCluster fields and roles this package writes.
  # Move it with rook-ceph-operator, and move the tag in rbac/sources.txt.
  rookRelease = "v1.21.5";

  rulesOf = file: (scope.rbac.vendored file).rules;

  atLeast = level: kix.availability.atLeast level availability;
  pick = kix.availability.pick availability;

  pools = import ./pools.nix {
    inherit
      scope
      lib
      kix
      availability
      ;
  };
  inherit (pools) failureDomain knownNodes placeOf;

  defaultDataDir = "/var/lib/rook/${ns}";

  dashboardPort = 7000;
  dashboardSecretName = "rook-ceph-dashboard-password";
  managerMetricsPort = 9283;
  exporterMetricsPort = 9926;

  # The exporter of Ceph 21.2 holds 264 MiB on x86-64 and 136 MiB on arm64, on
  # a node with one disk as with four. That of 20.2 holds 8 MiB. The crash
  # collector of 21.2 needs up to 290 MiB on x86-64 while it starts, and 7 MiB
  # afterwards.
  helpersNeedMore = config: lib.versionAtLeast config.release "21";

  podLabels.rook_cluster = ns;
  labelsOf = app: podLabels // { inherit app; };

  # Rook reads the version of the Ceph image with a Job for the CephCluster
  # and one more for every file system and object store. Each has another
  # `app` label and no `rook_cluster`, so the package gives them one label in
  # common for the network policy.
  versionJobLabels."app.kubernetes.io/component" = "ceph-version-job";

  sets = config: lib.attrsToList config.storage.volumeSets;
  setCount = config: lib.foldl' (n: s: n + s.value.count) 0 (sets config);
  deviceCount =
    config:
    lib.foldl' (n: node: n + builtins.length node.devices) 0 (builtins.attrValues config.storage.nodes);
  diskCount = config: deviceCount config + setCount config;
  portableSets = config: builtins.filter (s: s.value.portable) (sets config);

  # The zones of the storage nodes, or null when one of them is unknown.
  nodeZones =
    { config, clusterConfig }:
    let
      known = knownNodes clusterConfig;
      zones = map (node: known.${node}.labels.${clusterConfig.cluster.topology.zoneKey} or null) (
        builtins.attrNames config.storage.nodes
      );
    in
    if known == null || builtins.elem null zones then null else lib.unique zones;

  # How many separate OSDs, hosts, and zones hold storage. A volume set's
  # prepare Jobs are spread over at least three hosts or zones at "node" and
  # "zone" (`spreadOver`), and below that they may share one node.
  domains =
    { config, clusterConfig }:
    let
      nodeCount = builtins.length (builtins.attrNames config.storage.nodes);
      spreadCount = level: lib.optionals (atLeast level) (map (s: lib.min 3 s.value.count) (sets config));
      zones = nodeZones { inherit config clusterConfig; };
      most = lib.foldl' lib.max 0;
    in
    {
      osd = diskCount config;
      host = if portableSets config != [ ] then null else most ([ nodeCount ] ++ spreadCount "node");
      zone =
        if nodeCount > 0 && zones == null then
          null
        else
          most ([ (if zones == null then 0 else builtins.length zones) ] ++ spreadCount "zone");
    };

  stablePath =
    path: builtins.match "/dev/disk/by-(id|path|partuuid|partlabel)/[^/[:space:]]+" path != null;

  # CephCluster spec paths that `extraSpec` may not set. mergeGuarded names
  # the option to use instead.
  locked =
    map (path: [ path ]) [
      "cleanupPolicy"
      "continueUpgradeAfterChecksEvenIfNotHealthy"
      "csi"
      "disruptionManagement"
      "external"
      "monitoring"
      "network"
      "resources"
      "skipUpgradeChecks"
      "storage"
      "upgradeOSDRequiresHealthyPGs"
    ]
    ++ [
      {
        path = [ "dataDirHostPath" ];
        use = "dataDirHostPath";
      }
      {
        path = [ "cephVersion" ];
        use = "release";
      }
      {
        path = [ "mon" ];
        use = "monitors";
      }
      {
        path = [ "mgr" ];
        use = "managers";
      }
      {
        path = [ "dashboard" ];
        use = "dashboard.enabled";
      }
      {
        path = [
          "cephConfig"
          "global"
          "osd_pool_default_size"
        ];
        use = "copies";
      }
    ]
    ++ [
      [
        "labels"
        "cmdreporter"
      ]
      # Rook lets `all` win over `cmdreporter`.
      [
        "labels"
        "all"
        "app.kubernetes.io/component"
      ]
    ]
    ++ lib.optional (atLeast "node") [
      "placement"
      "mgr"
      "topologySpreadConstraints"
    ];
in
{
  meta = {
    name = "ceph-cluster";
    description = "Ceph storage cluster on named disks or block volumes, run by the Rook operator";
    owner = "platform";
    defaultAliases = [ "cephCluster" ];
    lifecycle = "stateful";
  };

  assertions =
    { config, clusterConfig, ... }:
    let
      nodes = config.storage.nodes;
      known = knownNodes clusterConfig;
      unknownNodes = lib.optionals (known != null) (
        builtins.filter (n: !(known ? ${n})) (builtins.attrNames nodes)
      );
      emptyNodes = builtins.filter (n: nodes.${n}.devices == [ ]) (builtins.attrNames nodes);
      perDevice = lib.concatLists (
        lib.mapAttrsToList (
          node: v:
          map (d: {
            inherit node;
            inherit (d) path;
          }) v.devices
        ) nodes
      );
      unstable = builtins.filter (d: !(stablePath d.path)) perDevice;
      repeated = builtins.filter (
        node: lib.unique (map (d: d.path) nodes.${node}.devices) != map (d: d.path) nodes.${node}.devices
      ) (builtins.attrNames nodes);
      badSets = builtins.filter (n: builtins.match "[a-z0-9]([-a-z0-9]{0,28}[a-z0-9])?" n == null) (
        builtins.attrNames config.storage.volumeSets
      );
      portable = portableSets config;
      zones = clusterConfig.cluster.capabilities.availabilityZones;
      zoneCount = if zones == null then 0 else builtins.length zones;
      have = domains { inherit config clusterConfig; };
      count = have.${failureDomain};
      dir = config.dataDirHostPath;
      inherit (config) copies release;
      image = "images.\"${release}\"";
      inherit (config.images.${release}) tag;
      tested = releases.${release}.tag;
      patch = builtins.match "v${lib.escapeRegex release}\\.([0-9]+)(-.*)?" tag;
      shrinks = "On a cluster with data, do not lower `copies`: Ceph then deletes the other copies at once. To run on less storage, move the data to a new cluster.";
    in
    [
      {
        assertion = nodes != { } || config.storage.volumeSets != { };
        option = "storage";
        message = "`storage` names no disk, so the Ceph cluster has nowhere to store data.";
        fix = "Ceph takes over every disk you name here. Name each node and its disks, such as `storage.nodes.node-a.devices = [ \"/dev/disk/by-id/nvme-...\" ];` (`ls -l /dev/disk/by-id` on the node lists them), or use volumes from an existing StorageClass with `storage.volumeSets.data = { count = 3; size = \"100Gi\"; storageClass = \"...\"; };`.";
      }
      {
        assertion = emptyNodes == [ ];
        option = "storage.nodes";
        message = "`storage.nodes.${builtins.head emptyNodes}` lists no devices. Rook would then create no storage on that node.";
        fix = "Set `storage.nodes.${builtins.head emptyNodes}.devices` to the paths of its disks, or remove the node.";
      }
      {
        assertion = unstable == [ ];
        option = "storage.nodes";
        message =
          let
            d = builtins.head unstable;
          in
          "`storage.nodes.${d.node}.devices` names the disk ${builtins.toJSON d.path}. That name can point to another disk after a reboot, and Ceph takes over the disk it gets.";
        fix = "Run `ls -l /dev/disk/by-id` on ${(builtins.head unstable).node}, and use the path that links to this disk, such as \"/dev/disk/by-id/nvme-...\". Paths under /dev/disk/by-path, /dev/disk/by-partuuid, and /dev/disk/by-partlabel also work.";
      }
      {
        assertion = repeated == [ ];
        option = "storage.nodes";
        message = "`storage.nodes.${builtins.head repeated}.devices` lists the same path twice. Remove one.";
      }
      {
        assertion = unknownNodes == [ ];
        option = "storage.nodes";
        message = "`storage.nodes` names the node \"${builtins.head unknownNodes}\", which is not in `cluster.nodes` (${lib.concatStringsSep ", " (builtins.attrNames known)}). Rook would skip it.";
        fix = "Use the node's `kubernetes.io/hostname` label as the name in `storage.nodes`, or add the node to `cluster.nodes`.";
      }
      {
        assertion = badSets == [ ];
        option = "storage.volumeSets";
        message = "The volume set name ${builtins.toJSON (builtins.head badSets)} cannot be used in the names of its claims. Use at most 30 lowercase letters, digits, and hyphens, and start and end with a letter or digit.";
      }
      {
        assertion = !(portable != [ ] && availability == "node");
        option = "storage.volumeSets";
        message = "`storage.volumeSets.${(builtins.head portable).name}.portable` is true, and this instance has availability \"node\". Ceph counts each portable volume as its own host, so it could put all copies of the data on one node.";
        fix = "Remove `portable`, or set `availability = \"zone\"` on a cluster with three zones.";
      }
      {
        assertion = !(availability == "zone" && zoneCount < 3);
        option = "availability";
        message = "This instance has availability \"zone\", and `cluster.capabilities.availabilityZones` lists ${toString zoneCount} zones. Ceph needs three zones, because its monitors need a majority after one zone is lost.";
        fix = "List the cluster's zones in `cluster.capabilities.availabilityZones`, or set `availability = \"node\"` on this instance.";
      }
      {
        # An empty `storage` has its own error above.
        assertion = have.osd == 0 || count == null || count >= copies;
        option = "storage";
        message = "`storage` is on ${toString count} ${placeOf.${failureDomain}}, and `copies` is ${toString copies}. At availability \"${availability}\" each copy needs its own, so Ceph could not place all copies.";
        fix = "${
          {
            osd = "Name at least ${toString copies} disks in `storage.nodes`, or set the `count` of a volume set to at least ${toString copies}.";
            host = "Name disks on at least ${toString copies} nodes in `storage.nodes`, or set the `count` of a volume set to at least ${toString copies}.";
            zone = "Name disks on nodes in at least ${toString copies} zones, or set the `count` of a volume set to at least ${toString copies}.";
          }
          .${failureDomain}
        } For a new cluster without data, you can set ${lib.optionalString (atLeast "pod") "`availability = \"none\"` and "}`copies = ${toString count}` instead. ${shrinks}";
      }
      (pools.enoughCopies {
        inherit copies;
        fix = "Set `copies` to at least 3. For a new cluster without data, you can set `availability = \"none\"` instead. ${shrinks}";
      })
      {
        assertion = lib.mod config.monitors.count 2 == 1;
        option = "monitors.count";
        message = "`monitors.count` is ${toString config.monitors.count}. Monitors need a majority, so an even number survives no more failures than one monitor fewer. Set an odd number.";
      }
      {
        assertion = !(atLeast "pod" && config.monitors.count < 3);
        option = "monitors.count";
        message = "`monitors.count` is 1, and this instance has availability \"${availability}\". With one monitor, all storage stops while that monitor restarts. Set `monitors.count` to 3, or set `availability = \"none\"`.";
      }
      {
        assertion = !(atLeast "pod" && config.managers.count < 2);
        option = "managers.count";
        message = "`managers.count` is 1, and this instance has availability \"${availability}\". Volumes cannot be created or resized while the only manager restarts. Set `managers.count` to 2, or set `availability = \"none\"`.";
      }
      {
        assertion =
          lib.hasPrefix "/" dir
          && !(lib.hasSuffix "/" dir)
          && !(lib.hasInfix "//" dir)
          && !(lib.hasInfix "/../" "${dir}/")
          && builtins.length (lib.splitString "/" dir) >= 4
          && !(lib.hasPrefix "/dev/" dir || lib.hasPrefix "/proc/" dir || lib.hasPrefix "/sys/" dir);
        option = "dataDirHostPath";
        message = "`dataDirHostPath` is ${builtins.toJSON dir}. Rook keeps the monitors' databases there, so it must be an absolute path of its own on the node's disk, at least three levels deep and without a trailing slash, such as \"${defaultDataDir}\".";
      }
      {
        assertion = patch != null;
        option = "${image}.tag";
        message = "`${image}.tag` is \"${tag}\", and `release` is \"${release}\". Kix reads the version from the tag, so it must name a version of that series, such as \"${tested}\".";
      }
      {
        assertion = !(release == "20.2" && patch != null && lib.toInt (builtins.head patch) < 1);
        option = "${image}.tag";
        message = "`${image}.tag` is \"${tag}\". Ceph v20.2.0 can corrupt data, and Rook advises against it. Use v20.2.1 or later, such as \"${tested}\".";
      }
    ]
    # Fewer than three zones has its own error above.
    ++ lib.optionals (availability != "zone" || zoneCount >= 3) [
      (pools.podsFit {
        inherit clusterConfig;
        option = "monitors.count";
        pods = config.monitors.count;
        what = "monitors";
      })
      (pools.podsFit {
        inherit clusterConfig;
        option = "managers.count";
        pods = config.managers.count;
        what = "managers";
      })
    ];

  # An imported operator has no out.release; the build refuses it first.
  deps.rookCephOperator.assertions = dep: [
    {
      assertion =
        !(dep.out ? release)
        ||
          lib.versions.majorMinor (lib.removePrefix "v" dep.out.release)
          == lib.versions.majorMinor (lib.removePrefix "v" rookRelease);
      message = "ceph-cluster writes the CephCluster fields and roles of Rook ${rookRelease}, and the rookCephOperator dependency runs ${dep.out.release}. Use the two packages from the same version of Kix.";
    }
  ];

  options =
    lib.recursiveUpdate
      (import ./options.nix {
        inherit
          lib
          kix
          releases
          defaultDataDir
          ;
        inherit (pools) copiesType;
      })
      {
        monitors.count = {
          default = pick {
            none = 1;
            pod = 3;
            node = 3;
            zone = 3;
          };
          defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 3; node = 3; zone = 3; }";
        };
        managers.count = {
          default = pick {
            none = 1;
            pod = 2;
            node = 2;
            zone = 2;
          };
          defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 2; node = 2; zone = 2; }";
        };
      };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        rookCephOperator,
        dashboardPassword ? null,
        prometheus ? null,
        ...
      }:
      let
        operator =
          if rookCephOperator.out ? crds.CephCluster then
            rookCephOperator.out
          else
            scope.fail {
              message = "the rookCephOperator dependency has no out.crds, as with an import. This package reads Rook's definitions and roles from it.";
              fix = "Wire a managed rook-ceph-operator instance with deps.rookCephOperator = ref.<namespace>.<instance>.";
            };
        operatorScope = scope.forService rookCephOperator;
        operatorNamespace = operatorScope.namespaceName;

        topology = clusterConfig.cluster.topology;
        encryptedVolumes = config.storage.encrypted;
        image = config.images.${config.release};

        password =
          if !config.dashboard.enabled then
            null
          else if dashboardPassword == null then
            scope.fail {
              option = "dashboard.enabled";
              message = "`dashboard.enabled` is true, and the instance has no `dashboardPassword` dependency. Rook would generate a password in the cluster.";
              fix = "Add a secret instance named ${dashboardSecretName} to the namespace ${ns} with the key `password`, and set `deps.dashboardPassword = ref.${ns}.${dashboardSecretName};` on this instance.";
            }
          else
            let
              dep = kix.contracts.secret.helpers.use {
                inherit scope;
                arg = "dashboardPassword";
                dep = dashboardPassword;
                keys = [ "password" ];
              };
            in
            if builtins.unsafeDiscardStringContext dep.out.name != dashboardSecretName then
              scope.fail {
                option = "dashboard.enabled";
                message = "the `dashboardPassword` dependency is the Secret \"${dep.out.name}\". Rook reads the dashboard password only from a Secret named ${dashboardSecretName}, and generates one when it is missing.";
                fix = "Rename the secret instance to ${dashboardSecretName}.";
              }
            else
              dep;

        saSubject = account: {
          kind = "ServiceAccount";
          name = account.out.name;
          namespace = ns;
        };
        operatorSubject = {
          kind = "ServiceAccount";
          name = operator.serviceAccount.out.name;
          namespace = operatorNamespace;
        };
        # Rook gives its pods these fixed names
        # (deploy/examples/common-second-cluster.yaml upstream).
        mkServiceAccount =
          accountName:
          scope.mkResource {
            apiVersion = "v1";
            kind = "ServiceAccount";
            name = accountName;
          };
        mkRole =
          roleName: file: subject:
          scope.rbac.mkRoleSet scope {
            subjects = [ subject ];
            roles.${roleName} = rulesOf file;
          };

        # Spread the Jobs that place a volume set's OSDs over at least three
        # nodes or zones, evenly. OSDs stay where their Job ran, so they
        # need no constraint of their own, and one could block a restart.
        spreadOver =
          setName:
          lib.optionals (atLeast "node") [
            {
              maxSkew = 1;
              minDomains = 3;
              topologyKey = if availability == "zone" then topology.zoneKey else topology.hostKey;
              whenUnsatisfiable = "DoNotSchedule";
              labelSelector = {
                matchLabels = podLabels // {
                  "ceph.rook.io/DeviceSet" = setName;
                };
                matchExpressions = [
                  {
                    key = "app";
                    operator = "In";
                    values = [
                      "rook-ceph-osd"
                      "rook-ceph-osd-prepare"
                    ];
                  }
                ];
              };
            }
          ];

        blockClaim =
          {
            claimName ? null,
            size,
            storageClass,
            mode,
          }:
          {
            spec = {
              accessModes = [ "ReadWriteOnce" ];
              volumeMode = mode;
              storageClassName = storageClass;
              resources.requests.storage = toString size;
            };
          }
          // lib.optionalAttrs (claimName != null) { metadata.name = claimName; };

        managerSpread = lib.optionals (config.managers.count > 1) (
          kix.availability.spreadConstraints {
            level = availability;
            selector = labelsOf "rook-ceph-mgr";
            inherit topology;
          }
        );

        placement =
          lib.optionalAttrs (config.tolerations != [ ]) { all.tolerations = config.tolerations; }
          // lib.optionalAttrs (managerSpread != [ ]) { mgr.topologySpreadConstraints = managerSpread; };

        allowed = clusterConfig.cluster.capabilities.criticalPriorityNamespaces;
        priorityClassNames = lib.optionalAttrs (allowed == null || builtins.elem ns allowed) {
          mon = "system-node-critical";
          osd = "system-node-critical";
          mgr = "system-cluster-critical";
        };

        # Linux before 7.0 cannot use Ceph's newer key type, aes256k, for
        # volumes. Ceph reports three warnings for as long as a client may use
        # the older one.
        csiKeyType = config.extraSpec.security.cephx.csi.keyType or "aes";

        baseSpec = {
          cephVersion = {
            image = kix.image.ref image;
            allowUnsupported = false;
          }
          // lib.optionalAttrs (image.pullPolicy != null) {
            imagePullPolicy = image.pullPolicy;
          };
          inherit (config) dataDirHostPath;
          upgradeOSDRequiresHealthyPGs = true;
          mon = {
            inherit (config.monitors) count;
            allowMultiplePerNode = !(atLeast "node");
          }
          // lib.optionalAttrs (availability == "zone") {
            # Rook puts exactly one monitor in each listed zone
            # (findAvailableZone in pkg/operator/ceph/cluster/mon/mon.go).
            failureDomainLabel = topology.zoneKey;
            zones = map (zone: { name = zone; }) (
              lib.take config.monitors.count clusterConfig.cluster.capabilities.availabilityZones
            );
          }
          // lib.optionalAttrs (config.monitors.volume != null) {
            volumeClaimTemplate = blockClaim {
              inherit (config.monitors.volume) size storageClass;
              mode = "Filesystem";
            };
          };
          mgr = {
            inherit (config.managers) count;
            allowMultiplePerNode = !(atLeast "node");
          };
          dashboard = {
            enabled = config.dashboard.enabled;
          }
          // lib.optionalAttrs config.dashboard.enabled {
            ssl = false;
            port = dashboardPort;
          };
          # Kix renders the monitors and alerts.
          monitoring.enabled = false;
          network.connections = {
            requireMsgr2 = true;
            encryption.enabled = config.encryptConnections;
            compression.enabled = false;
          };
          security.cephx.csi.keyType = csiKeyType;
          # Rook leaves a warning muted when its entry goes away, so every
          # entry stays and says "unmute" when the warning should show.
          healthCheck.muteHealthWarning =
            let
              muteWhen = condition: { policy = if condition then "mute" else "unmute"; };
            in
            lib.genAttrs [
              "AUTH_INSECURE_CLIENT_KEY_TYPE"
              "AUTH_INSECURE_KEYS_ALLOWED"
              "AUTH_INSECURE_KEYS_CREATABLE"
            ] (_: muteWhen (csiKeyType == "aes"))
            // {
              POOL_NO_REDUNDANCY = muteWhen (config.copies == 1);
            };
          # Ceph warns when it has fewer OSDs than this. Rook keeps the value
          # of an entry that goes away, so it is always set.
          cephConfig.global.osd_pool_default_size = toString config.copies;
          labels.cmdreporter = versionJobLabels;
          crashCollector.disable = false;
          logCollector.enabled = false;
          disruptionManagement.managePodBudgets = true;
          resources = {
            mon = config.monitors.resources;
            mgr = config.managers.resources;
            osd = config.storage.resources;
            # Values of Rook's Helm chart.
            prepareosd.requests = {
              cpu = "500m";
              memory = "50Mi";
            };
            mgr-sidecar = {
              requests = {
                cpu = "100m";
                memory = "40Mi";
              };
              limits.memory = "100Mi";
            };
            crashcollector = {
              requests = {
                cpu = "100m";
                memory = "60Mi";
              };
              limits.memory = if helpersNeedMore config then "512Mi" else "60Mi";
            };
            exporter = {
              requests = {
                cpu = "50m";
                memory = if helpersNeedMore config then "288Mi" else "50Mi";
              };
              limits.memory = if helpersNeedMore config then "512Mi" else "128Mi";
            };
          };
          storage = {
            useAllNodes = false;
            useAllDevices = false;
            allowDeviceClassUpdate = false;
            nodes = lib.mapAttrsToList (node: v: {
              name = node;
              devices = map (
                d:
                {
                  name = d.path;
                }
                // lib.optionalAttrs (d.deviceClass != null) { config.deviceClass = d.deviceClass; }
              ) v.devices;
            }) config.storage.nodes;
            storageClassDeviceSets = map (s: {
              inherit (s) name;
              inherit (s.value) count portable;
              encrypted = encryptedVolumes;
              preparePlacement.topologySpreadConstraints = spreadOver s.name;
              volumeClaimTemplates = [
                (blockClaim {
                  claimName = "data";
                  inherit (s.value) size storageClass;
                  mode = "Block";
                })
              ];
            }) (sets config);
          }
          // lib.optionalAttrs config.storage.encrypted { config.encryptedDevice = "true"; };
        }
        // lib.optionalAttrs (placement != { }) { inherit placement; }
        // lib.optionalAttrs (priorityClassNames != { }) { inherit priorityClassNames; };

        # Read only when the scope has an enforcer (kix.operandPolicy).
        netpol = scope.networkPolicyEnforcer.netpol;
        tcp = port: {
          inherit port;
          protocol = "TCP";
        };
        monitorPorts = [
          (tcp 3300)
          (tcp 6789)
        ];
        # ms_bind_port_min and ms_bind_port_max of the other daemons.
        daemonPorts = [
          (tcp 6800 // { endPort = 7300; })
        ];
        cephPorts = monitorPorts ++ daemonPorts;

        cephPolicy =
          suffix: args:
          kix.operandPolicy (
            {
              inherit scope;
              name = "${clusterName}-${suffix}";
              operandOf = self.cluster;
            }
            // args
          );
        apiServerPolicy =
          suffix: selector:
          cephPolicy "${suffix}-api-server" {
            inherit selector;
            egress = [
              netpol.dnsEgressRule
              netpol.apiServerEgressRule
            ];
          };

        podMonitor =
          {
            suffix,
            selector,
            portNumber,
          }:
          if config.metrics.enabled && prometheus != null then
            prometheus.out.mkPodMonitor scope {
              name = "${clusterName}-${suffix}";
              spec = {
                selector.matchLabels = selector;
                podMetricsEndpoints = [
                  (
                    {
                      inherit portNumber;
                      # Ceph's own labels, such as the pod of an OSD.
                      honorLabels = true;
                    }
                    // lib.optionalAttrs (config.metrics.interval != null) { inherit (config.metrics) interval; }
                  )
                ];
              };
              requires = [ self.cluster ];
            }
          else
            null;
      in
      {
        # The gateways of every ceph-object-store in this namespace share
        # `rgw` (pkg/operator/ceph/object/spec.go upstream), so it is here
        # and not in ceph-object-store.
        serviceAccounts = lib.genAttrs [
          "cmd-reporter"
          "default"
          "mgr"
          "osd"
          "rgw"
        ] (suffix: mkServiceAccount "rook-ceph-${suffix}");

        # Rook's operator manages this namespace through the first role; the
        # others belong to the cluster's own pods.
        operatorRole = scope.rbac.mkRoleSet scope {
          subjects = [ operatorSubject ];
          roles."rook-ceph-cluster-mgmt" = rulesOf ./rbac/clusterrole-rook-ceph-cluster-mgmt.json;
        };
        cmdReporterRole = mkRole "rook-ceph-cmd-reporter" ./rbac/role-rook-ceph-cmd-reporter.json (
          saSubject self.serviceAccounts.cmd-reporter
        );
        managerRole = mkRole "rook-ceph-mgr" ./rbac/role-rook-ceph-mgr.json (
          saSubject self.serviceAccounts.mgr
        );
        osdRole = mkRole "rook-ceph-osd" ./rbac/role-rook-ceph-osd.json (
          saSubject self.serviceAccounts.osd
        );
        # The manager reads the operator's settings in its namespace.
        managerSystemRole = operatorScope.rbac.mkRoleSet operatorScope {
          subjects = [ (saSubject self.serviceAccounts.mgr) ];
          roles."${ns}-ceph-mgr-system" = rulesOf ./rbac/clusterrole-rook-ceph-mgr-system.json;
        };
        clusterRoles = scope.rbac.mkClusterRoleSet scope {
          subjects = [ (saSubject self.serviceAccounts.mgr) ];
          roles."${ns}-ceph-mgr-cluster" = rulesOf ./rbac/clusterrole-rook-ceph-mgr-cluster.json;
        };
        osdClusterRole = scope.rbac.mkClusterRoleSet scope {
          subjects = [ (saSubject self.serviceAccounts.osd) ];
          roles."${ns}-ceph-osd" = rulesOf ./rbac/clusterrole-rook-ceph-osd.json;
        };

        cluster = scope.mkCR operator.crds.CephCluster {
          name = clusterName;
          # Ceph has no downgrade, also not between two point releases, and
          # Rook goes on after a warning (pkg/operator/ceph/cluster/version.go
          # upstream).
          dataVersion = kix.image.version image;
          requires =
            builtins.attrValues self.serviceAccounts
            ++ lib.concatMap builtins.attrValues [
              self.operatorRole
              self.cmdReporterRole
              self.managerRole
              self.osdRole
              self.managerSystemRole
              self.clusterRoles
              self.osdClusterRole
            ]
            ++ lib.optional (password != null) password
            # Volumes of this cluster are mounted and deleted through these
            # drivers. Rook holds the deletion of a pool or file system while
            # it has volumes, so a prune keeps the drivers until the last
            # volume is gone.
            ++ builtins.attrValues rookCephOperator.driverResources;
          spec = kix.mergeGuarded { inherit scope locked; } baseSpec config.extraSpec;
        };

        # Rook runs these pods, so Kix never renders them
        # (pkg/operator/ceph/cluster upstream).
        cephPods = scope.createdPods {
          needs = {
            privileged = "Ceph's storage daemons (OSDs) and the Jobs that prepare them open the node's disks (Rook v1.21.5).";
            runAsRoot = "OSD pods run as root to open disks, and the other Ceph pods run a root init container that sets the owner of their directories.";
            hostPath = {
              ${config.dataDirHostPath} = "Ceph keeps monitor databases, logs, and crash reports here.";
              "/dev" = "OSD pods open the disks in `storage`.";
              "/run/udev" = "OSD pods read which disk each device is.";
            }
            // lib.optionalAttrs (config.storage.nodes != { }) {
              "/" =
                "The Jobs that prepare the disks in `storage.nodes` mount the node's root read-only to run its lvm commands.";
            };
          }
          // lib.optionalAttrs (config.storage.volumeSets != { }) {
            capabilities.MKNOD = "OSD pods create a device file for their block volume.";
          }
          // lib.optionalAttrs config.storage.encrypted {
            hostIPC = "Pods that open encrypted disks wait for the node's udev through a shared semaphore.";
          };
        };

        # Ceph creates this pool itself, with 3 copies on 3 hosts, for the
        # managers' own data. Without the resource it never becomes healthy
        # on fewer hosts.
        mgrPool = scope.mkCR operator.crds.CephBlockPool {
          name = "builtin-mgr";
          requires = [ self.cluster ];
          spec = pools.replication config.copies // {
            name = ".mgr";
          };
        };

        dashboardService =
          if config.dashboard.enabled then
            scope.mkServiceRef {
              name = "rook-ceph-mgr-dashboard";
              selector = labelsOf "rook-ceph-mgr" // {
                mgr_role = "active";
              };
              ports = [
                {
                  name = "http-dashboard";
                  port = dashboardPort;
                  targetPort = dashboardPort;
                  protocol = "TCP";
                }
              ];
              requires = [ self.cluster ];
            }
          else
            null;

        # The active manager only: a standby serves no metrics.
        managerMonitor = podMonitor {
          suffix = "mgr";
          selector = labelsOf "rook-ceph-mgr" // {
            mgr_role = "active";
          };
          portNumber = managerMetricsPort;
        };
        exporterMonitor = podMonitor {
          suffix = "exporter";
          selector = labelsOf "rook-ceph-exporter";
          portNumber = exporterMetricsPort;
        };

        internalPolicy = cephPolicy "ceph" {
          selector = podLabels;
          egress = [
            netpol.dnsEgressRule
            (netpol.mkServiceEgressRule {
              selector = podLabels;
              namespace = ns;
              sourceNamespace = ns;
              ports = cephPorts;
            })
          ];
          ingress = [
            (netpol.mkCallerIngressRule {
              callerSelector = podLabels;
              callerNamespace = ns;
              ports = cephPorts;
            })
            (netpol.mkCallerIngressRule {
              callerSelector = operator.podSelector;
              callerNamespace = operatorNamespace;
              ports = cephPorts;
            })
          ]
          ++ lib.concatMap (
            type:
            lib.optional (operator.drivers.${type} != null) (
              netpol.mkCallerIngressRule {
                callerSelector = operator.driverControllerLabels.${type};
                callerNamespace = operatorNamespace;
                ports = cephPorts;
              }
            )
          ) (builtins.attrNames operator.drivers);
        };
        # The kernel clients and the CSI node plugins on the host network.
        nodeIngress =
          lib.genAttrs
            [
              "mon"
              "mgr"
              "osd"
              "mds"
            ]
            (
              daemon:
              cephPolicy "${daemon}-from-nodes" {
                selector = labelsOf "rook-ceph-${daemon}";
                ingress = [
                  (netpol.mkExternalIngressRule {
                    entities = [
                      "host"
                      "remote-node"
                    ];
                    ports = if daemon == "mon" then monitorPorts else daemonPorts;
                  })
                ];
              }
            );
        apiServerEgress = {
          mgr = apiServerPolicy "mgr" (labelsOf "rook-ceph-mgr");
          osd = apiServerPolicy "osd" (labelsOf "rook-ceph-osd");
          osdPrepare = apiServerPolicy "osd-prepare" (labelsOf "rook-ceph-osd-prepare");
          versionJobs = apiServerPolicy "cmd-reporter" versionJobLabels;
        }
        // lib.optionalAttrs (config.extraSpec.security.keyRotation.enabled or false) {
          osdKeyRotation = apiServerPolicy "osd-key-rotation" (labelsOf "rook-ceph-osd-key-rotation");
        };
        # The other end of the operator rule, in the operator's namespace.
        operatorEgress = kix.operandPolicy {
          scope = operatorScope;
          name = "${ns}-ceph-operator-egress";
          operandOf = null;
          selector = operator.podSelector;
          egress = [
            (netpol.mkServiceEgressRule {
              selector = podLabels;
              namespace = ns;
              sourceNamespace = operatorNamespace;
              ports = cephPorts;
            })
          ];
        };

        root = {
          resource = self.cluster;
          requires = [
            self.mgrPool
          ]
          ++ builtins.filter (r: r != null) (
            [
              self.dashboardService
              self.internalPolicy
              self.operatorEgress
            ]
            ++ builtins.attrValues self.nodeIngress
            ++ builtins.attrValues self.apiServerEgress
          );
          out = {
            clusterID = ns;
            inherit (config) dataDirHostPath;
            inherit (operator)
              crds
              drivers
              driverControllerLabels
              ;
            inherit availability podLabels;
            inherit (config) copies tolerations;
            domains = domains { inherit config clusterConfig; };
            dashboard =
              if self.dashboardService == null then
                null
              else
                {
                  host = self.dashboardService.out.fqdn;
                  inherit (self.dashboardService.out) port;
                };
            version = kix.image.version image;
            extraImages = [ (kix.image.ref image) ];
          };
        };
      }
    )

    (import ./alerts.nix {
      inherit clusterName ns diskCount;
    })
  ];
}
