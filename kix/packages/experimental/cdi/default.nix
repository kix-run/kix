# cdi: the Containerized Data Importer operator, which imports, uploads, and
# clones disk images into PersistentVolumeClaims.
#
# The package renders cdi-operator, its roles (rbac/*.json, vendored from
# upstream's operator bundle), the CDI custom resource definition, and a CDI
# resource. cdi-operator then runs cdi-apiserver, cdi-deployment (the
# controller), and cdi-uploadproxy in this namespace and installs the CRDs of
# its own kinds (DataVolume, DataImportCron, StorageProfile, and the rest).
# The deploy waits for the CDI resource to reach phase Deployed.
#
# A cluster runs one instance: the CDI resource, its CRD, and the CRDs and
# webhooks cdi-operator installs are cluster-wide, so `conflictsWith`
# refuses a second instance.
#
# Minimal instance:
#
#   instances.cdi.cdi.package = packages.experimental.cdi;
#
# A consumer takes `cdi` as a dependency and builds DataVolumes with
# out.mkDataVolume. A disk a virtual machine boots from belongs in the
# VirtualMachine's `dataVolumeTemplates` (kubevirt's out.mkVirtualMachine);
# clusters/test-virtualization.nix shows both.
#
#   blank = cdi.out.mkDataVolume scope {
#     name = "scratch";
#     spec = {
#       source.blank = { };
#       storage = {
#         accessModes = [ "ReadWriteOnce" ];
#         resources.requests.storage = "64Mi";
#       };
#     };
#   };
#
# A DataVolume's `storage` form takes the access and volume modes it omits
# from the StorageClass's StorageProfile. CDI fills a StorageProfile only for
# provisioners it recognises, which include kind's rancher.io/local-path. For
# others, the DataVolume stays unbound with ErrClaimNotValid unless it sets
# `storage.accessModes` or the StorageProfile's `spec.claimPropertySets` is
# set.
#
# An import with `pullMethod = "node"` mounts the registry image into the
# importer pod as an image volume, so the cluster must serve image volumes
# (on by default from Kubernetes 1.35). Imports with `pullMethod = "pod"`
# do not need them.
#
# Network policy: with an enforcer, the API server reaches cdi-apiserver (an
# aggregated API and the admission webhooks) and the operands reach DNS and
# the API server. cdi-deployment polls importer pods for progress on 8443,
# and cdi-uploadproxy forwards uploads to upload server pods on 8443. Those
# pods run in the DataVolume's namespace and are the consumer's to allow: an
# HTTP or registry import that pulls in a pod needs DNS, egress to its
# source, and ingress from cdi-deployment, which out.mkImporterPolicy builds.
# Imports with `pullMethod = "node"` and blank DataVolumes need neither. An
# upload, or a host-assisted clone, runs an upload server pod in the target
# namespace (out.mkUploadServerPolicy). A host-assisted clone also runs a
# cloner pod in the source namespace, which sends to the upload server and
# which cdi-deployment polls (out.mkClonerPolicy). A clone the storage
# provider performs (a CSI or snapshot clone) runs neither pod.
#
# Priority: cdi-operator gives its operands the PriorityClass named in the
# CDI resource, and without one `kubevirt-cluster-critical` (which the
# kubevirt package creates) if that class exists when it reconciles, else
# none. A `priorityClass` dependency (packages.priority-class) names the
# class and orders the CDI resource after it.
#
# Monitoring: cdi-operator creates its own ServiceMonitor and PrometheusRule
# in this namespace when the prometheus-operator CRDs exist. cdi-operator and
# cdi-deployment serve metrics over TLS on 8443. A scraper must present a
# bearer token that may get the /metrics URL. cdi-operator creates the
# cdi-metrics-reader ServiceAccount and ClusterRole for that.
#
# Upgrades: cdi-operator upgrades the operands, CRDs, and webhooks it
# installs when the deploy moves image.tag to a newer release. Existing
# DataVolumes and their claims stay as they are. Upstream documents no
# limit on skipping minor releases, and its upgrade lane moves through
# v1.35.0, v1.37.0, v1.40.0, and v1.49.0 to the release, skipping many. A
# deploy from v1.66.1 to v1.67.0 succeeded on kind and kept existing
# DataVolumes and their data. The CDI resource keeps phase
# Deployed from the old release until the new cdi-operator starts the
# upgrade, so the deploy can finish before the operands move. Read
# `status.observedVersion` to see when they have. cdi-operator refuses to
# go back: an older operator logs "operator downgraded, will not reconcile"
# and leaves the CDI resource and the operands as the newer release wrote
# them. Upstream offers no downgrade. The only way back is to uninstall CDI
# and install the older release. Uninstalling deletes the DataVolumes
# unless the CDI resource sets `uninstallStrategy =
# "BlockUninstallIfWorkloadsExist"`, which refuses the deletion while any
# exist.
#
# Escape hatches: `extraSpec`, deep-merged into the CDI resource's spec;
# `partsOverlays`; `scope.mkCR cdi.out.crds.DataVolume` for a DataVolume the
# deploy should not wait for.
#
# `out`:
#   out.crds.DataVolume
#   out.mkDataVolume scope { name; spec; annotations ? { }; ... }
#       A DataVolume that binds its claim at once, so it completes on a
#       WaitForFirstConsumer StorageClass without a consumer pod, and that
#       the deploy waits on until its phase is Succeeded.
#   out.mkImporterPolicy scope { name ? "<instance>-cdi-importer"; egress;
#                                operandOf; }
#       A policy in the caller's namespace for the importer pods CDI starts
#       there: DNS, the `egress` intent rules (for example
#       `[ { to = "world"; ports = [ { port = 443; protocol = "TCP"; } ]; } ]`
#       for a public registry), and ingress from cdi-deployment on 8443. The
#       default name carries the calling instance's name. Null when the
#       namespace has no enforcer. `operandOf` is the DataVolume in the
#       caller's namespace that CDI starts the pods for, as
#       kix.operandPolicy takes it. All three policy builders need it.
#   out.mkUploadServerPolicy scope { name ? "<instance>-cdi-upload-server";
#                                    cloneSourceNamespaces ? [ ]; operandOf; }
#       A policy in the caller's namespace for the upload server pods CDI
#       starts there: ingress on 8443 from cdi-uploadproxy and from the
#       cloner pods in each of `cloneSourceNamespaces`. Null without an
#       enforcer.
#   out.mkClonerPolicy scope { name ? "<instance>-cdi-cloner";
#                              targetNamespaces ? [ <caller's namespace> ];
#                              operandOf; }
#       A policy in the caller's namespace, the clone source's, for the
#       cloner pods CDI starts there: DNS, egress on 8443 to the upload
#       server pods in each of `targetNamespaces`, and ingress on 8443 from
#       cdi-deployment. Null without an enforcer. `operandOf` is the
#       DataVolume in the target namespace that CDI clones into. It is in
#       another namespace, so pass it as
#       "cdi.kubevirt.io/DataVolume/<namespace>/<name>".
#   out.operandSelectors.{importer, uploadServer, cloner, deployment, uploadProxy}
#       Pod labels of the importer, upload server, and cloner pods, and of
#       the cdi-deployment and cdi-uploadproxy pods.
#   out.extraImages
#       Every image cdi-operator runs, digest-pinned.
#   out.version
#       The CDI version `image.tag` names.
#
# root = the cdi-operator Deployment.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  # The upstream release: meta.version, the default image.tag, and the tag
  # in crds/sources.txt and rbac/sources.txt (kix-lib test
  # kubevirt-cdi-sources-match-release).
  release = "v1.67.0";

  name = scope.instanceName;
  ns = scope.namespaceName;

  readJSON = file: builtins.fromJSON (builtins.readFile file);

  # Each operand image: the index digest of its release tag (a digest
  # applies while the image keeps that tag) and the cdi-operator variables
  # it is passed in. The oVirt populator runs the importer image, as
  # upstream's bundle sets it.
  operands = {
    cdi-apiserver = {
      digest = "sha256:0f9c2a22bbcc3695b30d9d03db0fa4453a401998fe834f779e87a1419fa1dcef";
      env = [ "APISERVER_IMAGE" ];
    };
    cdi-cloner = {
      digest = "sha256:9ead98936dcc5c63dccb8715bedd4fdcbe20f5b49c389dbeffc4777446713724";
      env = [ "CLONER_IMAGE" ];
    };
    cdi-controller = {
      digest = "sha256:24f52839a0eac48162dac2eda0d217f0cd2e6a23217cab400eb3e29f25c6c4f1";
      env = [ "CONTROLLER_IMAGE" ];
    };
    cdi-importer = {
      digest = "sha256:9d49a41d918702dc43b407d48a8f4b9ee3c1c1f7c26912b8985c44e6685df162";
      env = [
        "IMPORTER_IMAGE"
        "OVIRT_POPULATOR_IMAGE"
      ];
    };
    cdi-uploadproxy = {
      digest = "sha256:52083d07b06c06d4bbf9560092ddbd957bea9d59d826f54d10d63492b2716bb3";
      env = [ "UPLOAD_PROXY_IMAGE" ];
    };
    cdi-uploadserver = {
      digest = "sha256:a135ca51c919583233615e7b602d1ad377215719508c1e24fadd3e9859ddaed6";
      env = [ "UPLOAD_SERVER_IMAGE" ];
    };
  };

  # Labels cdi-operator and cdi-deployment put on the pods they create
  # (pkg/operator/resources/namespaced, pkg/controller/import-controller.go,
  # upload-controller.go, and clone-controller.go at the release).
  # cdi-operator labels each operand pod with `cdi.kubevirt.io=<deployment
  # name>`, read from a running v1.67.0 install.
  operandSelectors = {
    importer = {
      app = "containerized-data-importer";
      "cdi.kubevirt.io" = "importer";
    };
    uploadServer = {
      app = "containerized-data-importer";
      "cdi.kubevirt.io" = "cdi-upload-server";
    };
    cloner = {
      app = "containerized-data-importer";
      "cdi.kubevirt.io" = "cdi-clone-source";
    };
    deployment = {
      app = "containerized-data-importer";
      "cdi.kubevirt.io" = "cdi-deployment";
    };
    uploadProxy."cdi.kubevirt.io" = "cdi-uploadproxy";
    apiServer."cdi.kubevirt.io" = "cdi-apiserver";
  };

  tcp = port: {
    inherit port;
    protocol = "TCP";
  };
in
{
  meta = {
    version = release;
    description = "KubeVirt Containerized Data Importer: the cdi-operator and a CDI resource; CDI imports disk images into PVCs";
    owner = "platform";
    defaultAliases = [ "cdi" ];
    # One instance per cluster; see the header.
    conflictsWith = [ "cluster:cdi" ];
    # CDI states no supported Kubernetes versions. These are the versions
    # its end-to-end lanes run at the release (automation/*.sh, TARGET).
    # No version is known to fail: the package's manifests use only core v1,
    # RBAC v1, and the CDI CRD, whose schema has no CEL validation, so
    # nothing is refused. Move `supported` with `release`.
    k8s.supported = {
      minVersion = "1.36";
      maxVersion = "1.37";
      source = "CDI's end-to-end test lanes";
    };
  };

  assertions =
    { config, ... }:
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "the CRD and RBAC roles in kix/packages/experimental/cdi/{crds,rbac} come from ${release}";
        fix = "To update this package to another version, change release in kix/packages/experimental/cdi/default.nix and the tag in crds/sources.txt and rbac/sources.txt, and then run uv run scripts/vendor-crds.py cdi.";
      })
    ]
    ++ map (n: {
      assertion = config.operandImages.${n}.pullPolicy == null;
      message = "operandImages.${n}.pullPolicy = \"${
        toString config.operandImages.${n}.pullPolicy
      }\" has no effect: cdi-operator gives every operand the CDI resource's imagePullPolicy, which is image.pullPolicy. Remove it.";
    }) (builtins.attrNames operands);

  options = {
    image = kix.options.image {
      repository = "quay.io/kubevirt/cdi-operator";
      tag = release;
      digest = "sha256:9341a4f3651429063b1206821bc94f86335f424a7fa228c26d2f59d0b1245f94";
      description = "Image of cdi-operator. Its major.minor must match the vendored CRD and roles. Each operand image defaults to this repository's registry and path with its own name (quay.io/kubevirt/<name>) and to this tag, and every operand uses this image's pullPolicy.";
    };

    operandImages = lib.mapAttrs (
      n: operand:
      kix.options.image {
        repository = "quay.io/kubevirt/${n}";
        tag = release;
        inherit (operand) digest;
        tagText = "config.image.tag";
        pullPolicy = null;
        description = "Image cdi-operator runs as ${n} (${lib.concatStringsSep ", " operand.env}). Listed in out.extraImages. Its repository follows image.repository and its tag image.tag; the CDI resource's imagePullPolicy applies, so pullPolicy must stay null.";
      }
    ) operands;

    # Requests from cdi-operator.yaml at the release. Upstream sets no
    # limits; these are the package's.
    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "150Mi";
      };
      limits = {
        cpu = "500m";
        memory = "512Mi";
      };
    };

    extraSpec = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Fields deep-merged into the CDI resource's spec, such as `config.featureGates`, `cloneStrategyOverride`, `workload`, or `infra.nodeSelector`. The package refuses `infra.apiServerReplicas`, `infra.deploymentReplicas`, and `infra.uploadProxyReplicas`, which follow the instance's availability, `imagePullPolicy`, which is image.pullPolicy, and, when the instance has a `priorityClass` dependency, `priorityClass`.";
    };
  };

  config =
    { config, ... }:
    {
      operandImages = lib.genAttrs (builtins.attrNames operands) (n: {
        repository = lib.mkDefault "${dirOf config.image.repository}/${n}";
        tag = lib.mkDefault config.image.tag;
      });
    };

  build =
    {
      self,
      config,
      priorityClass ? null,
      ...
    }:
    let
      pick = kix.availability.pick availability;
      operandRefs = lib.mapAttrs (_: kix.image.ref) config.operandImages;

      # cdi-operator runs one replica of each operand unless the CDI
      # resource asks for more.
      operandReplicas = pick {
        none = 1;
        pod = 2;
        node = 2;
        zone = 2;
      };

      baseSpec = {
        infra = {
          apiServerReplicas = operandReplicas;
          deploymentReplicas = operandReplicas;
          uploadProxyReplicas = operandReplicas;
        };
      }
      // lib.optionalAttrs (config.image.pullPolicy != null) {
        imagePullPolicy = config.image.pullPolicy;
      }
      // lib.optionalAttrs (priorityClass != null) {
        priorityClass = priorityClass.out.name;
      };

      operandEnvVars = lib.concatLists (
        lib.mapAttrsToList (
          n: operand:
          map (v: {
            name = v;
            value = operandRefs.${n};
          }) operand.env
        ) operands
      );

      # Policies for the pods cdi-operator runs in this namespace. The rules
      # are read only when an enforcer exists.
      operandPolicy =
        suffix: selector: intents:
        let
          translated = scope.networkPolicyEnforcer.netpol.translateIntentRules {
            intents.operand = intents;
          };
        in
        kix.operandPolicy {
          inherit scope selector;
          name = "${name}-${suffix}";
          operandOf = self.deployment;
          egress = translated.egressRules;
          ingress = translated.ingressRules;
        };

      # Return the arguments kix.operandPolicy takes from the caller of the
      # builder `caller`: `operandOf` when the caller passed it, because
      # kix.operandPolicy refuses a call without it, and the builder's name
      # for its errors.
      operandArgs =
        caller: args:
        {
          caller = "out.${caller}";
        }
        // lib.optionalAttrs (args ? operandOf) { inherit (args) operandOf; };

      mkImporterPolicy =
        consumerScope:
        {
          name ? "${consumerScope.instanceName}-cdi-importer",
          egress,
          operandOf ? null,
        }@args:
        let
          netpol = consumerScope.networkPolicyEnforcer.netpol;
          translated = netpol.translateIntentRules {
            intents.importer.egress = [ { to = "dns"; } ] ++ egress;
          };
        in
        kix.operandPolicy (
          operandArgs "mkImporterPolicy" args
          // {
            scope = consumerScope;
            inherit name;
            selector = operandSelectors.importer;
            egress = translated.egressRules;
            ingress = [
              (netpol.mkCallerIngressRule {
                callerSelector = operandSelectors.deployment;
                callerNamespace = ns;
                ports = [ (tcp 8443) ];
              })
            ];
          }
        );

      # Upload server pods receive an upload from cdi-uploadproxy, or a
      # host-assisted clone from a cloner pod in each source namespace.
      mkUploadServerPolicy =
        consumerScope:
        {
          name ? "${consumerScope.instanceName}-cdi-upload-server",
          cloneSourceNamespaces ? [ ],
          operandOf ? null,
        }@args:
        let
          from =
            callerSelector: callerNamespace:
            consumerScope.networkPolicyEnforcer.netpol.mkCallerIngressRule {
              inherit callerSelector callerNamespace;
              ports = [ (tcp 8443) ];
            };
        in
        kix.operandPolicy (
          operandArgs "mkUploadServerPolicy" args
          // {
            scope = consumerScope;
            inherit name;
            selector = operandSelectors.uploadServer;
            ingress = [
              (from operandSelectors.uploadProxy ns)
            ]
            ++ map (from operandSelectors.cloner) cloneSourceNamespaces;
          }
        );

      # A cloner pod streams the source volume to the upload server pod in
      # each target namespace, and cdi-deployment polls it for progress.
      mkClonerPolicy =
        consumerScope:
        {
          name ? "${consumerScope.instanceName}-cdi-cloner",
          targetNamespaces ? [ consumerScope.namespaceName ],
          operandOf ? null,
        }@args:
        let
          netpol = consumerScope.networkPolicyEnforcer.netpol;
        in
        kix.operandPolicy (
          operandArgs "mkClonerPolicy" args
          // {
            scope = consumerScope;
            inherit name;
            selector = operandSelectors.cloner;
            egress = [
              netpol.dnsEgressRule
            ]
            ++ map (
              namespace:
              netpol.mkServiceEgressRule {
                selector = operandSelectors.uploadServer;
                inherit namespace;
                sourceNamespace = consumerScope.namespaceName;
                ports = [ (tcp 8443) ];
              }
            ) targetNamespaces;
            ingress = [
              (netpol.mkCallerIngressRule {
                callerSelector = operandSelectors.deployment;
                callerNamespace = ns;
                ports = [ (tcp 8443) ];
              })
            ];
          }
        );

      # A DataVolume binds its claim once a pod consumes it when the
      # StorageClass is WaitForFirstConsumer. CDI binds at once when the
      # annotation is present, whatever its value
      # (pkg/controller/common/util.go ImmediateBindingRequested).
      #
      # The phase is Failed only when the claim is lost
      # (pkg/controller/datavolume/controller-base.go, the ClaimLost case in
      # updateStatus), after which the controller stops queueing the
      # DataVolume. A failed import pod keeps the phase at ImportInProgress
      # while CDI retries it.
      mkDataVolume =
        consumerScope: args:
        self.crds.dataVolumes.out.mkCR consumerScope (
          args
          // {
            annotations = (args.annotations or { }) // {
              "cdi.kubevirt.io/storage.bind.immediate.requested" = "true";
            };
            # DataVolumeStatus has no generation field, so the deploy reads
            # the phase as current.
            readiness = {
              path = "/status/phase";
              equals = "Succeeded";
              failed = [
                {
                  path = "/status/phase";
                  equals = "Failed";
                  hint = "The claim behind the DataVolume was lost. Recreate the DataVolume.";
                }
              ];
            };
          }
        );
    in
    {
      serviceAccount = scope.mkResource {
        apiVersion = "v1";
        kind = "ServiceAccount";
        name = "${name}-operator";
      };

      clusterRbac = scope.rbac.mkClusterRoleSet scope {
        subjects = [
          {
            kind = "ServiceAccount";
            name = self.serviceAccount.out.name;
            namespace = ns;
          }
        ];
        roles."${name}-operator-cluster" =
          (scope.rbac.vendored ./rbac/clusterrole-cdi-operator-cluster.json).rules;
      };

      operatorRbac = scope.rbac.mkRoleSet scope {
        subjects = [
          {
            kind = "ServiceAccount";
            name = self.serviceAccount.out.name;
            namespace = ns;
          }
        ];
        roles."${name}-operator" = (scope.rbac.vendored ./rbac/role-cdi-operator.json).rules;
      };

      deployment = scope.mkDeployment {
        name = "${name}-operator";
        # cdi-operator watches CDI objects from the start, so it waits for
        # the one definition the package ships. The definitions the operator
        # installs itself cannot be waited on here.
        requires = [
          self.crds.cdis
        ]
        ++ builtins.attrValues self.clusterRbac
        ++ builtins.attrValues self.operatorRbac;
        spec = {
          # cdi-operator holds a leader election lease, so a replacement pod
          # covers "pod" and a standby on another node covers "node".
          replicas = pick {
            none = 1;
            pod = 1;
            node = 2;
            zone = 2;
          };
          selector.matchLabels = scope.selectorLabels;
          template = {
            # Upstream's pod labels. The metrics Service cdi-operator creates
            # selects prometheus.cdi.kubevirt.io.
            metadata.labels = scope.selectorLabels // {
              name = "cdi-operator";
              "operator.cdi.kubevirt.io" = "";
              "cdi.kubevirt.io" = "cdi-operator";
              "prometheus.cdi.kubevirt.io" = "true";
            };
            spec = {
              serviceAccount = self.serviceAccount;
              terminationGracePeriodSeconds = 30;
              securityContext.runAsNonRoot = true;
              nodeSelector."kubernetes.io/os" = "linux";
              containers = [
                {
                  name = "cdi-operator";
                  image = kix.image.ref config.image;
                  imagePullPolicy = config.image.pullPolicy;
                  env = [
                    {
                      name = "DEPLOY_CLUSTER_RESOURCES";
                      value = "true";
                    }
                    {
                      name = "OPERATOR_VERSION";
                      value = builtins.unsafeDiscardStringContext config.image.tag;
                    }
                    {
                      name = "VERBOSITY";
                      value = "1";
                    }
                  ]
                  ++ operandEnvVars
                  ++ lib.optional (config.image.pullPolicy != null) {
                    name = "PULL_POLICY";
                    value = config.image.pullPolicy;
                  };
                  # The metrics port serves TLS and requires a bearer token,
                  # so the probes read the plain-HTTP health port, as
                  # cdi-operator.yaml does.
                  ports = [
                    (kix.port "metrics" 8443)
                    (kix.port "health" 8444)
                  ];
                  readinessProbe = {
                    httpGet = {
                      path = "/readyz";
                      port = "health";
                    };
                    initialDelaySeconds = 5;
                    periodSeconds = 10;
                    timeoutSeconds = 10;
                  };
                  livenessProbe = {
                    httpGet = {
                      path = "/healthz";
                      port = "health";
                    };
                    initialDelaySeconds = 5;
                    periodSeconds = 10;
                    timeoutSeconds = 10;
                  };
                  terminationMessagePolicy = "FallbackToLogsOnError";
                  resources = config.resources;
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                    readOnlyRootFilesystem = true;
                    runAsNonRoot = true;
                    seccompProfile.type = "RuntimeDefault";
                  };
                }
              ];
            };
          };
        };
      };

      cdiCR = scope.mkCR self.crds.cdis {
        inherit name;
        spec = kix.mergeGuarded {
          inherit scope;
          locked = [
            [
              "infra"
              "apiServerReplicas"
            ]
            [
              "infra"
              "deploymentReplicas"
            ]
            [
              "infra"
              "uploadProxyReplicas"
            ]
            [ "imagePullPolicy" ]
          ]
          ++ lib.optional (priorityClass != null) [ "priorityClass" ];
        } baseSpec config.extraSpec;
      };

      crds = {
        # cdi-operator rewrites this CRD once it runs and drops the
        # deprecated v1alpha1 version. The package cedes `spec.versions`, so
        # Kix ships upstream's list at creation and later deploys apply
        # without the field.
        cdis = scope.mkCRD {
          spec = (readJSON ./crds/cdis.cdi.kubevirt.io.json).spec;
          # Deleting the CDI resource uninstalls CDI, which deletes every
          # DataVolume unless `uninstallStrategy` blocks it.
          holdsData = true;
          ownership.cede = [ "spec.versions" ];
          controller = self.deployment;
          readiness = {
            path = "/status/phase";
            equals = "Deployed";
          };
        };

        # cdi-operator installs the DataVolume CRD once the CDI resource
        # exists. Readiness is stamped per DataVolume by out.mkDataVolume.
        dataVolumes = scope.mkCRDRef {
          group = "cdi.kubevirt.io";
          kind = "DataVolume";
          plural = "datavolumes";
          # Deleting a DataVolume deletes the PersistentVolumeClaim it made, which
          # is the disk.
          holdsData = true;
          # CDI's admission webhook refuses any change to a DataVolume's
          # spec. A deploy that changes it deletes the DataVolume, and its
          # disk, and creates it again. That stops until the deploy is run
          # with `--accept-migrations`.
          replaceOnChange = [ "spec" ];
          version = "v1beta1";
          installedBy = self.cdiCR;
          # cdi-operator runs the controller that reconciles DataVolumes and
          # removes their finalizers, so a DataVolume goes before it.
          controller = self.deployment;
        };
      };

      # Null without an enforcer. The API server reaches cdi-apiserver as an
      # aggregated API and an admission webhook; cdi-deployment polls
      # importer pods and cdi-uploadproxy forwards to upload server pods, in
      # other namespaces, on 8443.
      operandPolicies = {
        apiServer = operandPolicy "cdi-apiserver" operandSelectors.apiServer {
          ingress = [
            {
              from = "apiserver";
              ports = [ (tcp 8443) ];
            }
          ];
          egress = [
            { to = "dns"; }
            { to = "apiserver"; }
          ];
        };
        deployment = operandPolicy "cdi-deployment" operandSelectors.deployment {
          egress = [
            { to = "dns"; }
            { to = "apiserver"; }
            {
              to = "all-pods";
              ports = [ (tcp 8443) ];
            }
          ];
        };
        uploadProxy = operandPolicy "cdi-uploadproxy" operandSelectors.uploadProxy {
          ingress = [
            {
              from = "all-pods";
              ports = [ (tcp 8443) ];
            }
          ];
          egress = [
            { to = "dns"; }
            { to = "apiserver"; }
            {
              to = "all-pods";
              ports = [ (tcp 8443) ];
            }
          ];
        };
      };

      root = {
        resource = self.deployment;
        requires = [
          self.cdiCR
          self.crds.dataVolumes
        ]
        ++ builtins.filter (p: p != null) (builtins.attrValues self.operandPolicies);

        out = {
          crds.DataVolume = self.crds.dataVolumes;
          version = kix.image.version config.image;
          inherit
            mkDataVolume
            mkImporterPolicy
            mkUploadServerPolicy
            mkClonerPolicy
            ;
          operandSelectors = {
            inherit (operandSelectors)
              importer
              uploadServer
              cloner
              deployment
              uploadProxy
              ;
          };
          extraImages = builtins.attrValues operandRefs;
        };
      };
    };
}
