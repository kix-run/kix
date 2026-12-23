# rook-ceph-operator: the Rook operator, which runs Ceph storage clusters
# declared as ceph.rook.io resources, and the Ceph CSI drivers, which give
# pods volumes from them.
#
# The package applies Rook's CustomResourceDefinitions and those of the Ceph
# CSI operator (crds/), the two operators and their roles (rbac/), and one
# csi.ceph.io Driver each for RBD (block volumes) and CephFS (shared
# volumes). The Ceph CSI operator turns each Driver into a controller
# Deployment and a node plugin DaemonSet. This package creates no storage and
# touches no disk; the ceph-cluster package does that.
#
# Minimal instance:
#
#   instances.rook-ceph.rook-ceph-operator = {
#     package = packages.experimental.rook-ceph-operator;
#     approve.createdPods = { ... };  # the build error lists what to add
#   };
#
# The other packages: ceph-cluster (monitors, managers, and disks),
# ceph-block-pool (ReadWriteOnce volumes), ceph-filesystem (ReadWriteMany
# volumes), ceph-object-store (an S3 endpoint), and ceph-object-bucket (one
# bucket and key for an application).
#
# Dependencies:
#   snapshotController (optional)  the drivers run the csi-snapshotter
#                                  sidecar only with a provider of this role,
#                                  because the sidecar stops without the
#                                  snapshot definitions.
#   prometheus (optional)          a metrics Service and ServiceMonitor for
#                                  the Rook operator while
#                                  `metrics.enabled`.
#
# One instance per cluster (`conflictsWith`): the definitions are
# cluster-wide, and the Rook operator watches every namespace.
#
# Moving and renaming: the namespace is permanent once a volume exists. The
# names of the CSI drivers start with it, and every volume carries the name of
# its driver, which cannot change. In another namespace the drivers have other
# names, and pods with the old volumes no longer start. The instance itself can
# be renamed.
#
# Node requirements: the node plugins use the `rbd` and `ceph` kernel
# modules of the node. GKE's Container-Optimized OS has no `rbd` module, so
# the build warns on GKE while the RBD driver is on; use Ubuntu node images.
# NixOS nodes need `csi.nodePlugin.volumes` (the option has the value).
# Encrypted connections and the default msgr2 protocol need Linux 5.11.
#
# Privileges: the node plugins are privileged pods on every node, on the
# host's network, with /dev, /sys, /lib/modules, and the kubelet's plugin and
# pod directories mounted. The driver controllers mount /dev, /sys, and
# /lib/modules but are not privileged. The two operators need nothing from
# the host. The instance approves the driver pods in `approve.createdPods`.
#
# Object bucket claims are off (ROOK_DISABLE_OBJECT_BUCKET_CLAIM), and their
# definitions are left out. A claim makes Rook generate the access key, and
# deleting a claim whose class has reclaimPolicy Delete deletes every object
# in the bucket. ceph-object-bucket takes the key from the user instead.
#
# Upgrades: a new version of Kix can bring a new Rook release. Rook supports
# one minor release at a time (1.20 to 1.21) and documents no way back. When the
# operator starts at a new release it updates the monitors, managers, OSDs,
# metadata servers, and gateways of every cluster in that order, and checks
# Ceph's health between steps (Documentation/Upgrade/rook-upgrade.md
# upstream). Volumes stay mounted through an upgrade. A node plugin update
# does not unmount volumes.
#
# Network policy: both operators reach the API server and DNS. ceph-cluster
# and ceph-object-store open the paths from the Rook operator to their pods.
# The Ceph CSI operator writes a NetworkPolicy for each driver controller
# that allows all egress. The node plugins use the host network, where
# network policy does not apply.
#
# Alerts, with a prometheus dependency and `metrics.enabled`:
#   RookCephOperatorDown (warning)             the operator does not answer a
#                                              scrape. Ceph keeps serving;
#                                              failed monitors are not
#                                              replaced, and node drains can
#                                              block.
#   RookCephOperatorReconcileErrors (warning)  the operator fails to apply a
#                                              ceph.rook.io resource.
# The Ceph alerts are in ceph-cluster.
#
# Limits: no NFS or NVMe-oF driver, no CSI-Addons, no volume group
# snapshots, no COSI, and no mirroring. The Driver resource reports no
# status, so a deploy does not wait for the driver pods.
#
# `out`:
#   out.crds.<Kind>       the handle of each ceph.rook.io kind.
#   out.drivers.rbd, out.drivers.cephfs
#                         the CSI driver (provisioner) names, or null.
#   out.driverControllerLabels.rbd, .cephfs
#                         labels of the driver controller pods.
#   out.podSelector       the Rook operator pod's labels.
#   out.serviceAccount    the Rook operator's ServiceAccount.
#   out.release           the Rook release.
#   out.version           the version `image.tag` names.
#
# root = the Rook operator Deployment.
#
# Moving to another release: read the breaking changes in upstream's upgrade
# guide. Set `release`, and `csiOperatorRelease` and the CSI images from
# deploy/examples/images.txt, with their digests. Move the tag in
# crds/sources.txt, rbac/sources.txt, and ceph-cluster's rbac/sources.txt,
# run `uv run scripts/vendor-crds.py rook-ceph-operator ceph-cluster`, and
# compare the Deployments and settings below with operator.yaml and
# csi-operator.yaml. Then run the kix-lib tests rook-ceph-*.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  # meta.version, the default image.tag, and the tag in crds/sources.txt and
  # rbac/sources.txt.
  release = "v1.21.5";
  # The Ceph CSI operator that Rook's csi-operator.yaml pins at `release`.
  csiOperatorRelease = "v1.1.1";

  # No name or selector here contains the name of the instance, so renaming the
  # instance updates the same Deployments and does not start a second operator.
  name = "rook-ceph-operator";
  ns = scope.namespaceName;

  crdSpec = file: (builtins.fromJSON (builtins.readFile ./crds/${file}.json)).spec;
  rulesOf = file: (scope.rbac.vendored file).rules;

  podLabels."app.kubernetes.io/name" = name;
  # Kix's own labels tell the two operators apart by component.
  csiOperatorLabels = podLabels // {
    "app.kubernetes.io/component" = "csi-operator";
  };
  rookLabels = podLabels // {
    "app.kubernetes.io/component" = "operator";
  };

  metricsPort = 8080;
  csiHealthPort = 8081;
  metricsServiceName = "${name}-metrics";

  driverTypes = [
    "rbd"
    "cephfs"
  ];
  # The Ceph CSI operator accepts only names that end this way
  # (internal/controller/driver_controller.go), and Rook looks for volumes of
  # drivers named after its namespace.
  driverNames = lib.genAttrs driverTypes (type: "${ns}.${type}.csi.ceph.com");
  driverControllerLabels = lib.mapAttrs (_: driver: { app = "${driver}-ctrlplugin"; }) driverNames;

  enabledDrivers = config: builtins.filter (type: config.csi.${type}.enabled) driverTypes;

  # Entries of rook-ceph-operator-config that the package sets, or refuses
  # when `value` is null, with the reason.
  ownedSettings = {
    ROOK_CEPH_ALLOW_LOOP_DEVICES = {
      value = "false";
      reason = "Loop devices are for Rook's own tests.";
    };
    ROOK_CREATE_CSI_OPERATOR_RESOURCES = {
      value = "true";
      reason = "The CSI drivers read the monitor addresses from the resources Rook creates.";
    };
    ROOK_ENABLE_DISCOVERY_DAEMON = {
      value = "false";
      reason = "The discovery daemon is a privileged pod on every node, and Rook needs it only to list devices that nobody named.";
    };
    ROOK_ENFORCE_HOST_NETWORK = {
      value = "false";
      reason = "Network policy does not apply to pods on the host network.";
    };
    ROOK_OPERATOR_METRICS_BIND_ADDRESS = {
      value = ":${toString metricsPort}";
      reason = "The metrics Service uses port ${toString metricsPort}.";
    };
    ROOK_CURRENT_NAMESPACE_ONLY = {
      value = "false";
      reason = "ceph-cluster instances run in their own namespaces.";
    };
    ROOK_CUSTOM_HOSTNAME_LABEL = {
      value = null;
      reason = "ceph-cluster places storage by the kubernetes.io/hostname label.";
    };
    ROOK_OBC_WATCH_OPERATOR_NAMESPACE = {
      value = null;
      reason = "Object bucket claims are off. Use ceph-object-bucket.";
    };
    ROOK_OBC_PROVISIONER_NAME_PREFIX = {
      value = null;
      reason = "Object bucket claims are off. Use ceph-object-bucket.";
    };
    ROOK_OBC_ALLOW_ADDITIONAL_CONFIG_FIELDS = {
      value = null;
      reason = "Object bucket claims are off. Use ceph-object-bucket.";
    };
  };
in
{
  meta = {
    name = "rook-ceph-operator";
    warnings.gkeNodeImage.description = "The RBD driver runs on GKE, whose default node image has no `rbd` kernel module";
    version = release;
    description = "Rook operator for Ceph storage clusters, with the Ceph CSI drivers for block and shared volumes";
    owner = "platform";
    defaultAliases = [ "rookCephOperator" ];
    conflictsWith = [ "cluster:rookCephOperator" ];
    # Annotations Rook reads on its resources and Deployments
    # (pkg/operator/ceph/controller/cleanup.go upstream).
    annotationDomains = [ "rook.io" ];
    # Move `supported` with `release`. No version outside the range is known
    # to fail.
    k8s.supported = {
      minVersion = "1.32";
      maxVersion = "1.37";
      source = "the Kubernetes Version section of Rook's prerequisites at ${release}";
    };
  };

  assertions =
    { config, ... }:
    let
      owned = builtins.filter (k: ownedSettings ? ${k}) (builtins.attrNames config.settings);
      unnamed = builtins.filter (
        v: !(v.volume ? name) || (v.mount.name or null) != v.volume.name || !(v.mount ? mountPath)
      ) config.csi.nodePlugin.volumes;
    in
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "the CRDs and roles in kix/packages/experimental/rook-ceph-operator come from Rook ${release}";
        fix = "To update this package to another version, follow the instructions at the top of kix/packages/experimental/rook-ceph-operator/default.nix.";
      })
      (kix.image.checkRelease {
        inherit (config.csiOperator) image;
        release = csiOperatorRelease;
        reason = "the csi.ceph.io CRDs in kix/packages/experimental/rook-ceph-operator/crds come from Ceph CSI operator ${csiOperatorRelease}";
        fix = "To update this package to another version, follow the instructions at the top of kix/packages/experimental/rook-ceph-operator/default.nix.";
      })
      {
        assertion = owned == [ ];
        option = "settings";
        message = "`settings.${builtins.head owned}` is set by this package. ${
          ownedSettings.${builtins.head owned}.reason
        } Remove `settings.${builtins.head owned}`.";
      }
      {
        assertion = unnamed == [ ];
        option = "csi.nodePlugin.volumes";
        message = "An entry of `csi.nodePlugin.volumes` has no `volume.name`, no `mount.mountPath`, or a `mount.name` that differs from its `volume.name`. Set the same `name` in `volume` and `mount`, and set `mount.mountPath`.";
      }
    ];

  warnings =
    { config, clusterConfig, ... }:
    lib.optional (clusterConfig.cluster.provider == "gke" && config.csi.rbd.enabled) {
      rule = "gkeNodeImage";
      option = "csi.rbd.enabled";
      message = "GKE's default node image, Container-Optimized OS, has no `rbd` kernel module, so pods on such nodes cannot mount volumes from a ceph-block-pool. Kix cannot see which image the nodes use.";
      fix = "Use an Ubuntu node image (`ubuntu_containerd`) for every node whose pods use these volumes. If only shared volumes are needed, set `csi.rbd.enabled = false`.";
    };

  options =
    lib.recursiveUpdate
      (import ./options.nix {
        inherit
          lib
          kix
          release
          csiOperatorRelease
          ;
      })
      {
        csi.controllerPlugin.replicas = {
          default = kix.availability.pick availability {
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
        snapshotController ? null,
        prometheus ? null,
        ...
      }:
      let
        drivers = enabledDrivers config;
        kubeletDir = lib.removeSuffix "/" config.csi.kubeletDir;

        # The priority class for storage pods, or none in a namespace where
        # the cluster refuses the built-in critical classes.
        allowed = clusterConfig.cluster.capabilities.criticalPriorityNamespaces;
        priority =
          class:
          lib.optionalAttrs (allowed == null || builtins.elem ns allowed) { priorityClassName = class; };

        saSubject = account: {
          kind = "ServiceAccount";
          name = account.out.name;
          namespace = ns;
        };
        mkServiceAccount =
          accountName:
          scope.mkResource {
            apiVersion = "v1";
            kind = "ServiceAccount";
            name = accountName;
            extra.automountServiceAccountToken = true;
          };

        crd =
          file: args:
          scope.mkCRD (
            {
              spec = crdSpec file;
              controller = self.deployment;
              readiness = null;
            }
            // args
          );
        # The status fields Rook sets on a resource once it has applied it.
        # It retries every failure, so no phase is final.
        phaseReady = {
          path = "/status/phase";
          equals = "Ready";
        };
        csiCrd =
          file:
          crd file {
            controller = self.csiOperator;
            # These hold connection settings and driver configuration.
            holdsData = false;
            usesAtLeast = _: { };
          };

        extraHostPaths = builtins.filter (p: p != null) (
          map (v: v.volume.hostPath.path or null) config.csi.nodePlugin.volumes
        );
      in
      {
        serviceAccount = mkServiceAccount "rook-ceph-system";
        csiOperatorServiceAccount = mkServiceAccount "ceph-csi-controller-manager";

        # The Ceph CSI operator gives the driver pods these accounts: the
        # prefix in CSI_SERVICE_ACCOUNT_PREFIX, the driver type, and the
        # plugin.
        driverServiceAccounts = lib.listToAttrs (
          lib.concatMap (
            type:
            map
              (plugin: {
                name = "${type}-${plugin}";
                value = mkServiceAccount "ceph-csi-${type}-${plugin}-sa";
              })
              [
                "ctrlplugin"
                "nodeplugin"
              ]
          ) drivers
        );

        clusterRole = scope.rbac.mkClusterRoleSet scope {
          subjects = [ (saSubject self.serviceAccount) ];
          roles = {
            "${name}-global" = rulesOf ./rbac/clusterrole-rook-ceph-global.json;
            "${name}-system" = rulesOf ./rbac/clusterrole-rook-ceph-system.json;
          };
        };
        role = scope.rbac.mkRoleSet scope {
          subjects = [ (saSubject self.serviceAccount) ];
          roles."${name}-system" = rulesOf ./rbac/role-rook-ceph-system.json;
        };
        csiOperatorClusterRole = scope.rbac.mkClusterRoleSet scope {
          subjects = [ (saSubject self.csiOperatorServiceAccount) ];
          roles."${name}-csi-manager" = rulesOf ./rbac/clusterrole-ceph-csi-manager-role.json;
        };
        csiOperatorRole = scope.rbac.mkRoleSet scope {
          subjects = [ (saSubject self.csiOperatorServiceAccount) ];
          roles."${name}-csi-leader-election" = rulesOf ./rbac/role-ceph-csi-leader-election-role.json;
        };
        driverClusterRoles = lib.mapAttrs (
          key: account:
          scope.rbac.mkClusterRoleSet scope {
            subjects = [ (saSubject account) ];
            roles."${name}-csi-${key}" = rulesOf (./rbac + "/clusterrole-ceph-csi-${key}-cr.json");
          }
        ) self.driverServiceAccounts;
        driverRoles = lib.mapAttrs (
          key: account:
          scope.rbac.mkRoleSet scope {
            subjects = [ (saSubject account) ];
            roles."${name}-csi-${key}" = rulesOf (./rbac + "/role-ceph-csi-${key}-r.json");
          }
        ) self.driverServiceAccounts;

        # Some fields cannot change after creation, such as the CephCluster's
        # `dataDirHostPath`. No kind here sets `replaceOnChange` for them,
        # because replacing the resource would delete the data behind it. The
        # API server refuses the change, and the deploy stops.
        crds = {
          # Deleting a CephCluster removes the monitors' keys and, for storage
          # on PersistentVolumeClaims, the claims that hold the data
          # (pkg/operator/ceph/cluster/osd/deviceSet.go upstream).
          cephClusters = crd "cephclusters.ceph.rook.io" {
            holdsData = true;
            # status.observedGeneration moves only with the phase Ready
            # (pkg/operator/ceph/controller/conditions.go upstream).
            readiness = phaseReady;
            usesAtLeast =
              cr:
              let
                spec = cr.spec or { };
                storage = spec.storage or { };
                sets = storage.storageClassDeviceSets or [ ];
                total = lib.foldl' builtins.add 0;
                devices = total (map (n: builtins.length (n.devices or [ ])) (storage.nodes or [ ]));
                volumes = total (map (s: s.count or 0) sets);
                podOf =
                  key: count:
                  kix.usage.times count (kix.usage.ofPod [ { resources = (spec.resources or { }).${key} or { }; } ]);
              in
              kix.usage.add (
                [
                  (podOf "mon" (spec.mon.count or 1))
                  (podOf "mgr" (spec.mgr.count or 1))
                  (podOf "osd" (devices + volumes))
                ]
                ++ lib.concatMap (
                  s:
                  map (
                    t:
                    kix.usage.times (s.count or 0) {
                      persistentvolumeclaims = 1;
                      "requests.storage" = t.spec.resources.requests.storage or null;
                    }
                  ) (s.volumeClaimTemplates or [ ])
                ) sets
              );
          };
          # Deleting one of these deletes the pools behind it. The build
          # estimates the use of the main containers only.
          cephBlockPools = crd "cephblockpools.ceph.rook.io" {
            holdsData = true;
            readiness = phaseReady;
            usesAtLeast = _: { };
          };
          cephFilesystems = crd "cephfilesystems.ceph.rook.io" {
            holdsData = true;
            readiness = phaseReady;
            # One pod for each active server and one for its standby.
            usesAtLeast =
              cr:
              let
                server = cr.spec.metadataServer or { };
                standby = if server.activeStandby or false then 2 else 1;
              in
              kix.usage.times (standby * (server.activeCount or 1)) (
                kix.usage.ofPod [ { resources = server.resources or { }; } ]
              );
          };
          cephObjectStores = crd "cephobjectstores.ceph.rook.io" {
            holdsData = true;
            readiness = phaseReady;
            usesAtLeast =
              cr:
              let
                gateway = cr.spec.gateway or { };
              in
              kix.usage.add [
                (kix.usage.times (gateway.instances or 1) (
                  kix.usage.ofPod [ { resources = gateway.resources or { }; } ]
                ))
                { services = 1; }
              ];
          };
          # Rook refuses to delete a user that owns buckets, but skips that
          # check when it cannot read the object store
          # (pkg/operator/ceph/object/user/controller.go upstream).
          cephObjectStoreUsers = crd "cephobjectstoreusers.ceph.rook.io" {
            holdsData = true;
            readiness = phaseReady;
            usesAtLeast = _: { };
          };
          cephFilesystemSubVolumeGroups = crd "cephfilesystemsubvolumegroups.ceph.rook.io" {
            holdsData = true;
            readiness = phaseReady;
            usesAtLeast = _: { };
          };
          cephBlockPoolRadosNamespaces = crd "cephblockpoolradosnamespaces.ceph.rook.io" {
            holdsData = true;
            readiness = phaseReady;
            usesAtLeast = _: { };
          };
          cephObjectStoreAccounts = crd "cephobjectstoreaccounts.ceph.rook.io" { holdsData = true; };
          cephObjectRealms = crd "cephobjectrealms.ceph.rook.io" { holdsData = true; };
          cephObjectZoneGroups = crd "cephobjectzonegroups.ceph.rook.io" { holdsData = true; };
          cephObjectZones = crd "cephobjectzones.ceph.rook.io" { holdsData = true; };
          # Their exports and gateway state are stored in Ceph, not in the
          # resource, but Rook cleans some of it up on delete.
          cephNFSes = crd "cephnfses.ceph.rook.io" { holdsData = true; };
          cephNVMeOFGateways = crd "cephnvmeofgateways.ceph.rook.io" { holdsData = true; };
          cephClients = crd "cephclients.ceph.rook.io" { holdsData = false; };
          cephBucketNotifications = crd "cephbucketnotifications.ceph.rook.io" { holdsData = false; };
          cephBucketTopics = crd "cephbuckettopics.ceph.rook.io" { holdsData = false; };
          cephCOSIDrivers = crd "cephcosidrivers.ceph.rook.io" { holdsData = false; };
          cephFilesystemMirrors = crd "cephfilesystemmirrors.ceph.rook.io" { holdsData = false; };
          cephRBDMirrors = crd "cephrbdmirrors.ceph.rook.io" { holdsData = false; };

          # No `controller`, so that Kix deletes a Driver in the background. In
          # the foreground it would wait until the driver pods are gone, and
          # the Ceph CSI operator creates them again while the Driver exists,
          # also when the Driver is being deleted (Reconcile in
          # internal/controller/driver_controller.go, v1.1.1). Each Driver
          # requires the operator instead.
          csiDrivers = crd "drivers.csi.ceph.io" {
            controller = null;
            holdsData = false;
            usesAtLeast = _: { };
          };
          csiOperatorConfigs = csiCrd "operatorconfigs.csi.ceph.io";
          csiCephConnections = csiCrd "cephconnections.csi.ceph.io";
          csiClientProfiles = csiCrd "clientprofiles.csi.ceph.io";
          csiClientProfileMappings = csiCrd "clientprofilemappings.csi.ceph.io";
          csiClientProfileReplications = csiCrd "clientprofilereplications.csi.ceph.io";
        };

        # The operator reads this ConfigMap by its fixed name and follows
        # changes to it (pkg/operator/k8sutil/configmap.go upstream).
        operatorSettings = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "rook-ceph-operator-config";
          data =
            lib.mapAttrs (_: s: s.value) (lib.filterAttrs (_: s: s.value != null) ownedSettings)
            // config.settings;
        };

        deployment = scope.mkDeployment {
          inherit name;
          availability = {
            max = "none";
            reason = "The Rook operator has no leader election, so two pods would change the Ceph cluster at the same time. Ceph keeps serving while the operator restarts.";
          };
          accept = [
            {
              rule = "reliability.hasCpuLimit";
              reason = "Rook v1.21.5 sets no CPU limit in operator.yaml. A throttled operator would be slower to replace a failed monitor.";
            }
            {
              rule = "reliability.hasLivenessProbe";
              reason = "Rook v1.21.5 serves no health endpoint, and its own manifests set no probe.";
            }
            {
              rule = "reliability.hasReadinessProbe";
              reason = "Rook v1.21.5 serves no health endpoint, and its own manifests set no probe.";
            }
          ];
          requires = [
            self.operatorSettings
          ]
          ++ builtins.attrValues self.crds
          ++ builtins.attrValues self.clusterRole
          ++ builtins.attrValues self.role;
          spec = {
            replicas = 1;
            # Two operators at once would both change the Ceph cluster.
            strategy.type = "Recreate";
            # Rook has no readiness probe and exits in its first seconds when
            # its setup is wrong. Without this wait, Kix would count such a pod
            # as ready and then wait for a Ceph cluster nobody builds.
            minReadySeconds = 10;
            selector.matchLabels = rookLabels;
            template = {
              metadata.labels = rookLabels;
              spec = {
                serviceAccount = self.serviceAccount;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 2016;
                  runAsGroup = 2016;
                  fsGroup = 2016;
                  seccompProfile.type = "RuntimeDefault";
                };
                # Upstream's value: move the operator soon after its node is
                # lost, because it replaces monitors and frees volumes there.
                tolerations = [
                  {
                    key = "node.kubernetes.io/unreachable";
                    operator = "Exists";
                    effect = "NoExecute";
                    tolerationSeconds = 5;
                  }
                ];
                containers = [
                  (
                    {
                      # Rook finds its own image by this container name, and
                      # exits when no container has it.
                      name = "rook-ceph-operator";
                      image = kix.image.ref config.image;
                      args = [
                        "ceph"
                        "operator"
                      ];
                      env = kix.mkEnvVars {
                        NODE_NAME.valueFrom.fieldRef.fieldPath = "spec.nodeName";
                        POD_NAME.valueFrom.fieldRef.fieldPath = "metadata.name";
                        POD_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace";
                        ROOK_DISABLE_OBJECT_BUCKET_CLAIM = "true";
                        # The Ceph daemons write to their host directories
                        # without a privileged container. OpenShift needs it.
                        ROOK_HOSTPATH_REQUIRES_PRIVILEGED = "false";
                        ROOK_CEPH_MON_RUN_AS_ROOT = "false";
                      };
                      ports = [ (kix.port "metrics" metricsPort) ];
                      resources = config.resources;
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        capabilities.drop = [ "ALL" ];
                        readOnlyRootFilesystem = true;
                      };
                      volumeMounts = [
                        {
                          name = "rook-config";
                          mountPath = "/var/lib/rook";
                        }
                        {
                          name = "ceph-config";
                          mountPath = "/etc/ceph";
                        }
                        {
                          name = "tmp";
                          mountPath = "/tmp";
                        }
                      ];
                    }
                    // lib.optionalAttrs (config.image.pullPolicy != null) {
                      imagePullPolicy = config.image.pullPolicy;
                    }
                  )
                ];
                volumes = [
                  {
                    name = "rook-config";
                    emptyDir = { };
                  }
                  {
                    name = "ceph-config";
                    emptyDir = { };
                  }
                  {
                    name = "tmp";
                    emptyDir = { };
                  }
                ];
              };
            };
          };
        };

        metricsService =
          if config.metrics.enabled && prometheus != null then
            self.deployment
            |> kix.service.fromWorkload {
              name = metricsServiceName;
              labels."app.kubernetes.io/component" = "metrics";
              ports = [
                {
                  name = "metrics";
                  port = metricsPort;
                  targetPort = "metrics";
                  protocol = "TCP";
                }
              ];
            }
            |> scope.mkResource
          else
            null;

        csiOperator = scope.mkDeployment {
          name = "${name}-csi";
          availability = {
            max = "none";
            reason = "The Ceph CSI operator only creates and updates the driver pods, so volumes keep working while it restarts.";
          };
          requires = [
            self.crds.csiDrivers
            self.crds.csiOperatorConfigs
            self.crds.csiCephConnections
            self.crds.csiClientProfiles
            self.crds.csiClientProfileMappings
            self.crds.csiClientProfileReplications
          ]
          ++ builtins.attrValues self.csiOperatorClusterRole
          ++ builtins.attrValues self.csiOperatorRole;
          spec = {
            replicas = 1;
            selector.matchLabels = csiOperatorLabels;
            template = {
              metadata.labels = csiOperatorLabels;
              spec = {
                serviceAccount = self.csiOperatorServiceAccount;
                terminationGracePeriodSeconds = 10;
                securityContext = {
                  runAsNonRoot = true;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  (
                    {
                      name = "manager";
                      image = kix.image.ref config.csiOperator.image;
                      command = [ "/manager" ];
                      args = [ "--leader-elect" ];
                      env = kix.mkEnvVars {
                        OPERATOR_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace";
                        CSI_SERVICE_ACCOUNT_PREFIX = "ceph-csi-";
                        # Empty: this namespace only. Rook creates the
                        # connection of every Ceph cluster here.
                        WATCH_NAMESPACE = "";
                      };
                      ports = [ (kix.port "health" csiHealthPort) ];
                      livenessProbe = {
                        httpGet = {
                          path = "/healthz";
                          port = csiHealthPort;
                        };
                        initialDelaySeconds = 15;
                        periodSeconds = 20;
                      };
                      readinessProbe = {
                        httpGet = {
                          path = "/readyz";
                          port = csiHealthPort;
                        };
                        initialDelaySeconds = 5;
                        periodSeconds = 10;
                      };
                      resources = config.csiOperator.resources;
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        capabilities.drop = [ "ALL" ];
                        readOnlyRootFilesystem = true;
                      };
                    }
                    // lib.optionalAttrs (config.csiOperator.image.pullPolicy != null) {
                      imagePullPolicy = config.csiOperator.image.pullPolicy;
                    }
                  )
                ];
              };
            };
          };
        };

        # The images of the driver pods, by the keys the Ceph CSI operator
        # reads (internal/controller/defaults.go). The name differs from
        # Rook's rook-csi-operator-image-set-configmap, which Rook empties
        # when it finds the images of an older release in it.
        csiImages = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-csi-images";
          data = lib.mapAttrs (_: kix.image.ref) config.csi.images;
        };

        # The Ceph CSI operator reads the OperatorConfig of this name.
        csiOperatorConfig = scope.mkCR self.crds.csiOperatorConfigs {
          name = "ceph-csi-operator-config";
          spec.driverSpecDefaults = {
            log.verbosity = 0;
            imageSet.name = self.csiImages.out.name;
            enableMetadata = true;
            generateOMapInfo = false;
            deployCsiAddons = false;
            fsGroupPolicy = "File";
            # Without the snapshot definitions the csi-snapshotter sidecar
            # exits, and the controller pod with it.
            snapshotPolicy = if snapshotController != null then "volumeSnapshot" else "none";
            nodePlugin = {
              kubeletDirPath = kubeletDir;
              enableSeLinuxHostMount = false;
              updateStrategy = {
                type = "RollingUpdate";
                rollingUpdate.maxUnavailable = 1;
              };
              resources = {
                inherit (config.csi.nodePlugin.resources) plugin registrar;
              };
            }
            // priority "system-node-critical"
            // lib.optionalAttrs (config.csi.nodePlugin.tolerations != [ ]) {
              inherit (config.csi.nodePlugin) tolerations;
            }
            // lib.optionalAttrs (config.csi.nodePlugin.volumes != [ ]) {
              inherit (config.csi.nodePlugin) volumes;
            };
            controllerPlugin = {
              inherit (config.csi.controllerPlugin) replicas;
              hostNetwork = false;
              privileged = false;
              # Required node anti-affinity leaves no room for a surge pod.
              deploymentStrategy.type = "Recreate";
              resources = {
                inherit (config.csi.controllerPlugin.resources) plugin;
              }
              // lib.genAttrs [
                "attacher"
                "provisioner"
                "resizer"
                "snapshotter"
              ] (_: config.csi.controllerPlugin.resources.sidecars);
            }
            // priority "system-cluster-critical"
            // lib.optionalAttrs (config.csi.controllerPlugin.tolerations != [ ]) {
              inherit (config.csi.controllerPlugin) tolerations;
            };
          };
        };

        driverResources = lib.genAttrs drivers (
          type:
          scope.mkCR self.crds.csiDrivers {
            name = driverNames.${type};
            requires = [
              self.csiOperator
              self.csiOperatorConfig
              self.driverServiceAccounts."${type}-ctrlplugin"
              self.driverServiceAccounts."${type}-nodeplugin"
            ]
            ++ lib.concatMap builtins.attrValues [
              self.driverClusterRoles."${type}-ctrlplugin"
              self.driverClusterRoles."${type}-nodeplugin"
              self.driverRoles."${type}-ctrlplugin"
              self.driverRoles."${type}-nodeplugin"
            ];
            spec = lib.optionalAttrs (type == "cephfs") { cephFsClientType = "kernel"; };
          }
        );

        # The Ceph CSI operator creates the driver pods, so Kix never renders
        # them (internal/controller/driver_controller.go and
        # internal/utils/csi.go upstream).
        driverPods =
          if drivers == [ ] then
            null
          else
            scope.createdPods {
              needs = {
                privileged = "The Ceph CSI node plugin maps block devices and mounts file systems for the pods on its node (Ceph CSI operator v1.1.1).";
                allowPrivilegeEscalation = "The Ceph CSI node plugin runs mount and rbd commands as root.";
                capabilities.SYS_ADMIN = "Mounting a file system needs SYS_ADMIN.";
                runAsRoot = "The Ceph CSI pods run as root to use the node's devices and the kubelet's sockets.";
                hostNetwork = "A volume's kernel client uses the network of the pod that mounted it, so the node plugin mounts from the node's own network, which outlives the pod.";
                hostPath = {
                  "/dev" = "The Ceph CSI pods use block devices that the rbd kernel module creates in /dev.";
                  "/sys" = "The Ceph CSI pods map and unmap rbd devices through /sys/bus/rbd.";
                  "/lib/modules" = "The Ceph CSI pods load the rbd and ceph kernel modules.";
                  "/run/mount" = "The node plugin shares the node's mount table with its mount commands.";
                  "${kubeletDir}/plugins" =
                    "The node plugin serves its CSI socket and stages volumes under the kubelet's plugin directory.";
                  "${kubeletDir}/plugins_registry" = "The node plugin registers its CSI socket with the kubelet.";
                  "${kubeletDir}/pods" = "The node plugin mounts volumes into the kubelet's pod directories.";
                }
                // lib.genAttrs extraHostPaths (
                  path: "`csi.nodePlugin.volumes` mounts ${path} into the node plugin."
                );
              }
              // lib.optionalAttrs (builtins.elem "rbd" drivers) {
                hostPID = "The RBD node plugin enters the node's process namespace to map devices.";
              };
            };

        root = {
          resource = self.deployment;
          requires = [
            self.csiOperator
          ]
          ++ builtins.attrValues self.driverResources
          ++ lib.optional (self.metricsService != null) self.metricsService;
          out = {
            crds = {
              CephCluster = self.crds.cephClusters;
              CephBlockPool = self.crds.cephBlockPools;
              CephFilesystem = self.crds.cephFilesystems;
              CephObjectStore = self.crds.cephObjectStores;
              CephObjectStoreUser = self.crds.cephObjectStoreUsers;
              CephFilesystemSubVolumeGroup = self.crds.cephFilesystemSubVolumeGroups;
              CephBlockPoolRadosNamespace = self.crds.cephBlockPoolRadosNamespaces;
              CephClient = self.crds.cephClients;
            };
            drivers = lib.genAttrs driverTypes (type: self.driverResources.${type}.out.name or null);
            inherit driverControllerLabels release;
            podSelector = self.deployment.out.selector;
            serviceAccount = self.serviceAccount;
            version = kix.image.version config.image;
            extraImages = builtins.attrValues (lib.mapAttrs (_: kix.image.ref) config.csi.images);
          };
        };
      }
    )

    # DI passes a build function only the arguments its formals name, so
    # the wrapper names every argument kix.monitor reads.
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      let
        sel = ''namespace="${ns}",service="${metricsServiceName}"'';
        operator = "Rook operator ${ns}/${name}";
      in
      kix.monitor {
        inherit name;
        service = "metricsService";
        alerts = {
          RookCephOperatorDown = {
            expr = "sum by (namespace, service) (up{${sel}}) == 0 or absent(up{${sel}})";
            "for" = "15m";
            severity = "warning";
            summary = "The Rook operator is down.";
            description = "The ${operator} has not answered a scrape for 15 minutes. Ceph clusters keep serving, but changes to them are not applied, failed monitors are not replaced, and a node drain can stay blocked. Check the Deployment ${name} in ${ns}.";
          };
          RookCephOperatorReconcileErrors = kix.reconcileErrorsAlert {
            selector = sel;
            inherit operator;
            summary = "The Rook operator fails to apply Ceph resources.";
            impact = "a CephCluster, pool, file system, or object store may not match its spec";
            nextStep = "Check the operator's log and `kubectl get cephcluster,cephblockpool,cephfilesystem,cephobjectstore -A` for the resource and its message.";
          };
        };
      } args
    )
  ];
}
