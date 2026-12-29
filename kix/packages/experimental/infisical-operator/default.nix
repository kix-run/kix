# infisical-operator: the Infisical Kubernetes operator, which syncs secrets
# between Infisical and Kubernetes Secrets and ConfigMaps.
#
# The package renders the controller, its RBAC, the nine custom resource
# definitions it watches, and an InfisicalConnection named `default` that
# points at `address`. An InfisicalAuth without `infisicalConnectionRef` uses
# that connection. The connection's IsReady condition means the operator
# reached `<address>/api/status`, so the first deploy finishes only once
# Infisical is reachable from the operator's pods.
#
# The controller reads and writes Secrets and ConfigMaps in every namespace
# and mints ServiceAccount tokens (for the Kubernetes auth method). Upstream
# requires both. Every instance watches every namespace, so a cluster runs
# one: `conflictsWith` and `annotationDomains` each refuse a second
# instance whatever its aliases.
#
# Minimal instance:
#
#   instances.infisical.infisical-operator.package = packages.experimental.infisical-operator;
#
# Dependencies:
#   prometheus (optional)  metrics Service and ServiceMonitor.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, a
# PrometheusRule `<instance>-alerts` selects the metrics Service's series.
#   InfisicalOperatorDown (warning)             no operator replica answers a
#                                               scrape. Synced Secrets and
#                                               ConfigMaps stay as they are,
#                                               but changes in Infisical do
#                                               not reach them.
#   InfisicalOperatorReconcileErrors (warning)  reconciles of one kind fail
#                                               for 15 minutes, such as a
#                                               sync that Infisical refuses.
# The operator registers no admission webhooks. Fewer ready replicas than
# desired is left to prometheus-default-rules
# (KubeDeploymentReplicasMismatch).
#
# Network policy: the package's intent opens TCP 443 to destinations outside
# the cluster. When the cluster enforces egress policy, an `address` inside
# the cluster or on another port fails the build until a
# `networkPolicy.platformIntents` entry selects the operator's pods and
# reaches it; the error gives the entry.
#
# Escape hatches: `extraArgs` and `env` for the operator; `partsOverlays` on
# parts `deployment` and `connection`.
#
# `extraArgs = [ "--namespace-isolation" ]` makes the operator refuse a
# v1beta1 resource that references an object in another namespace. The
# default connection and `mkInfisicalAuth`'s default reference are in the
# operator's namespace, so with isolation on, auths in other namespaces need
# their own InfisicalConnection.
#
# `out`:
#   out.mkInfisicalSecret scope { name; spec; }        (v1alpha1)
#   out.mkInfisicalStaticSecret scope { name; spec; }  (v1beta1)
#       Build the two kinds that write Secrets and ConfigMaps. Each target's
#       metadata is set explicitly (empty unless the caller sets it), and a
#       missing target namespace defaults to the caller's. Without explicit
#       metadata the operator copies the custom resource's labels and
#       annotations onto the object it creates, Kix's identity annotation
#       included, and `kix gc` then deletes that object as Kix-managed
#       garbage. Both refuse a custom resource with nowhere to write. The
#       custom resource requires the default connection, so it is applied
#       after the operator is running and Infisical is reachable. The result
#       carries `out.secretRef { name ? null; keys; type ? null; }`, a
#       `scope.mkSecretRef` for one of its Secret targets that is ordered
#       after the custom resource.
#   out.mkInfisicalAuth scope { name; spec; }
#       Sets `spec.infisicalConnectionRef` to the default connection when the
#       spec has none, which also orders the auth after the connection.
#   out.mkInfisicalDynamicSecret
#       Throws. The operator always copies an InfisicalDynamicSecret's
#       annotations onto the lease Secret it creates.
#   out.crds.{ClusterGenerator,InfisicalConnection,InfisicalPushSecret}
#       For `scope.mkCR`. These kinds create no Kubernetes object. There are
#       no handles for InfisicalSecret and InfisicalStaticSecret, so their
#       managed objects always go through the builders above, and none for
#       InfisicalAuth, which `mkInfisicalAuth` covers. There is no builder or
#       handle for InfisicalDynamicSecretLease yet. Without `metadata` on a
#       target, the operator copies the custom resource's labels and
#       annotations onto the Secret it writes.
#   out.version
#       The Infisical operator version `image.tag` names.
#
# Consumer pattern, in an instance that depends on `infisicalOperator`:
#
#   identity = scope.mkSecretRef { name = "infisical-identity"; keys = [ "clientId" "clientSecret" ]; };
#   auth = infisicalOperator.out.mkInfisicalAuth scope {
#     name = "billing";
#     spec = {
#       method = "universal";
#       universal = {
#         clientIdRef = { inherit ((self.identity.out.keyRef "clientId").valueFrom.secretKeyRef) name key; namespace = scope.namespaceName; };
#         clientSecretRef = { inherit ((self.identity.out.keyRef "clientSecret").valueFrom.secretKeyRef) name key; namespace = scope.namespaceName; };
#       };
#     };
#   };
#   sync = infisicalOperator.out.mkInfisicalStaticSecret scope {
#     name = "billing";
#     spec = {
#       infisicalAuthRef = { name = self.auth.out.name; namespace = scope.namespaceName; };
#       syncOptions.refreshInterval = "1m";
#       sources = [ { projectId = "<project id>"; environmentSlug = "prod"; secretPath = "/"; } ];
#       targets = [ { name = "billing"; kind = "Secret"; creationPolicy = "Owner"; } ];
#     };
#   };
#   credentials = self.sync.out.secretRef { keys = [ "API_KEY" ]; };
#
# Known limit: `kix deploy` writes its bookkeeping annotations in a second
# request after each apply. The operator writes an InfisicalAuth's status
# with an update that fails if the object changed since it read it, only
# logs that failure, and ignores metadata-only changes. An auth applied while
# the operator runs can therefore stay without IsReady, and the deploy waits
# on it until its readiness timeout; the InfisicalStaticSecret that names it
# does not sync meanwhile. Restarting the operator
# (`kubectl -n <namespace> rollout restart deployment/<instance>`) or
# updating a Secret the auth references makes the operator reconcile the
# auth again.
# A connection built from `out.crds.InfisicalConnection` has the same limit.
#
# Self-hosted Infisical behind a private CA: mount the CA through
# `partsOverlays` on part `deployment` and set `SSL_CERT_FILE` with `env`,
# which covers every kind; or set `spec.tls.caCertificate` on part
# `connection` through `partsOverlays`, and `spec.tls` on each v1alpha1
# custom resource. Without either, the deploy waits on the connection's
# IsReady until it times out.
#
# Upgrades: from 0.11.23, an InfisicalPushSecret with `updatePolicy: None`
# never changes a key that already exists in Infisical. 0.11.22 overwrote the
# keys the resource had created, so it replaced a generated password at each
# operator start and resync. Without `updatePolicy` the operator still
# overwrites the keys the resource created. Upstream states no upgrade path.
# The release changes no CRD and no RBAC rule. Tested on kind from 0.11.22
# against a self-hosted Infisical: 0.11.23 reconciled the InfisicalAuth,
# InfisicalStaticSecret, and InfisicalPushSecrets that 0.11.22 left behind.
# Going back is a deploy of the older package. At its first start, 0.11.22
# overwrites the keys that a resource with `updatePolicy: None` created.
# From 0.11.22, the operator serves InfisicalDynamicSecretLease. 0.11.20
# ignores the kind and neither renews nor revokes a lease. Before you go back
# that far, delete each InfisicalDynamicSecretLease while the newer operator
# still runs, so that it revokes the lease and removes the finalizer. Kix
# keeps the CRD, so delete it by hand afterwards.
# From 0.11.20, `spec.gcpIdToken.workloadIdentity` is in the InfisicalAuth
# CRD. Going back to 0.11.19 drops it from every InfisicalAuth the next time
# the object is written, and the older operator then signs in as its own
# service account. Before you go back that far, delete or change each
# InfisicalAuth that sets `workloadIdentity`.
# From 0.11.17, upstream starts the InfisicalStaticSecretPush controller with
# the manager and needs a patch verb on apps. Going back to 0.11.10 or older
# keeps the InfisicalStaticSecretPush CRD, which the old operator ignores.
# Delete that CRD by hand once no InfisicalStaticSecretPush remains.
#
# root = the operator Deployment.

{
  scope,
  lib,
  kix,
  availability,
}:
let
  # The upstream release: meta.version, the default image.tag, the CRD tag
  # in crds/sources.txt (the test infisical-operator-sources-match-release
  # checks it), and the RBAC rules in the build.
  release = "v0.11.23";

  name = scope.instanceName;
  ns = scope.namespaceName;

  metricsPort = 8080;
  healthPort = 8081;
  # The metrics Service, whose name the alerts select on.
  metricsServiceName = "${name}-metrics";

  egress = import ./egress.nix { inherit lib kix; };

  inherit (scope.rbac)
    group
    core
    grant
    full
    readWrite
    watch
    allow
    emit
    restrictTo
    finalize
    mkClusterRoleSet
    mkRoleSet
    ;
  apps = group "apps" [
    "daemonsets"
    "deployments"
    "statefulsets"
  ];
  authn = group "authentication.k8s.io" [ "tokenreviews" ];
  coord = group "coordination.k8s.io" [ "leases" ];
  infisical = group "secrets.infisical.com" [ ];

  vendored =
    plural: (builtins.fromJSON (builtins.readFile ./crds/${plural}.secrets.infisical.com.json)).spec;
  condition = type: status: {
    condition = {
      type = "secrets.infisical.com/${type}";
      inherit status;
    };
  };

  # The operator trims a trailing "/" and then "/api" from the address and
  # appends "/api" for API calls. The package does the same, so the default
  # connection and INFISICAL_HOST_API agree.
  stripTrailingSlashes = s: builtins.head (builtins.match "(.*[^/])/*" s);
  normaliseAddress = address: lib.removeSuffix "/api" (stripTrailingSlashes address);

  # Labels and annotations are the operator's own fields, so empty maps here
  # keep Kix's labels and annotations off the object the operator creates.
  # Without them the operator copies the custom resource's metadata, the
  # kix.run identity annotation included, and `kix gc` deletes that object.
  emptyMetadata = {
    annotations = { };
    labels = { };
  };
in
{
  meta = {
    version = release;
    description = "Infisical Kubernetes operator, which syncs secrets between Infisical and Kubernetes Secrets";
    owner = "platform";
    defaultAliases = [ "infisicalOperator" ];
    # One instance per cluster; see the header.
    conflictsWith = [ "cluster:infisicalOperator" ];
    # Workloads opt in to restarts on secret change with
    # secrets.infisical.com/auto-reload.
    annotationDomains = [ "secrets.infisical.com" ];
    # Upstream states support for Kubernetes 1.29 through 1.33 in the
    # supported-versions list on its Kubernetes documentation page. Its CI
    # runs envtest at 1.33 and one kind cluster, which does not narrow that
    # list. The CRDs carry no validation rules and the manifests use only v1
    # APIs, so no hard range is set.
    k8s.supported = {
      minVersion = "1.29";
      maxVersion = "1.33";
      source = "the supported-versions list in Infisical's Kubernetes operator documentation";
    };
    # Infisical Cloud serves its API on TCP 443. meta is static, so this
    # intent cannot follow `address`; under egress enforcement the build
    # refuses an address it does not cover unless a platform intent does
    # (egress.nix).
    network.intents.infisicalApi.egress = [
      {
        to = "world";
        ports = [
          {
            port = 443;
            protocol = "TCP";
          }
        ];
      }
    ];
  };

  assertions =
    { config, ... }:
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "the CRDs and RBAC in kix/packages/experimental/infisical-operator are from ${release}";
        fix = "To update this package to another version, change release in default.nix and the tag in crds/sources.txt, run uv run scripts/vendor-crds.py infisical-operator, and compare the manager ClusterRole against config/rbac/role.yaml at the new tag.";
      })
    ];

  options = {
    image = kix.options.image {
      repository = "docker.io/infisical/kubernetes-operator";
      tag = release;
      digest = "sha256:2048a986eccd75f1929e00deffa46a30503b5988f804f57ccee9978b96de88a5";
    };

    address = lib.mkOption {
      type = lib.types.strMatching "https?://[^/]+.*";
      default = "https://app.infisical.com";
      description = ''
        Infisical URL, for the default InfisicalConnection and the
        operator's INFISICAL_HOST_API. Infisical Cloud EU is
        `https://eu.infisical.com`. A trailing `/` or `/api` is removed, as
        the operator does. The operator must reach `<address>/api/status`
        for the first deploy to finish. When the cluster enforces egress
        policy, an address inside the cluster or on a port other than 443
        also needs a `networkPolicy.platformIntents` entry, which the build
        error spells out. For a private CA, see the package header.
      '';
    };

    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "64Mi";
      };
      limits = {
        cpu = "500m";
        memory = "128Mi";
      };
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Arguments appended to the operator's own. The package owns --leader-elect, --health-probe-bind-address, --metrics-bind-address, and --metrics-secure.";
    };

    env = kix.options.env;

    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        prometheus ? null,
        ...
      }:
      let
        addr = normaliseAddress config.address;
        hasMetrics = config.metrics.enabled && prometheus != null;

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            owned = [
              {
                vars.INFISICAL_HOST_API = "${addr}/api";
                from = "the address option";
                fix = "Set address instead, so the default InfisicalConnection and the network intent agree with it.";
              }
            ];
          } config.env
        );

        # The operator parses flags with Go's flag package (cmd/main.go
        # upstream).
        args = kix.mergeArgs {
          inherit scope;
          parser = "go";
          args = [
            {
              flags = [ "--leader-elect" ];
              reason = "leader election keeps one controller active when multiple replicas run.";
            }
            {
              flags = [ "--health-probe-bind-address=:${toString healthPort}" ];
              reason = "the liveness and readiness probes use port ${toString healthPort}.";
            }
            {
              flags = [ "--metrics-bind-address=:${toString metricsPort}" ];
              reason = "the container's metrics port and the metrics Service use port ${toString metricsPort}.";
            }
            # The operator serves metrics over TLS with a self-signed
            # certificate and no authentication, so plain HTTP exposes nothing
            # more and the ServiceMonitor needs no TLS settings.
            {
              flags = [ "--metrics-secure=false" ];
              reason = "the ServiceMonitor scrapes metrics over plain HTTP.";
            }
          ];
        } config.extraArgs;

        egressProblem = egress.check {
          inherit clusterConfig;
          egressEnforced = kix.endpoints.egressEnforced scope;
          address = addr;
          namespace = ns;
          intentName = "${name}-egress";
          inherit (scope) selectorLabels;
        };

        plurals = map (crd: crd.rawManifest.spec.names.plural) (builtins.attrValues self.crds);
        subjects = [
          {
            kind = "ServiceAccount";
            name = self.serviceAccount.out.name;
            namespace = ns;
          }
        ];

        managerRbac = mkClusterRoleSet scope {
          inherit subjects;
          # From config/rbac/role.yaml at the release tag.
          roles.${name} = grant [
            (core.configmaps |> readWrite)
            (core.secrets |> readWrite)
            (
              core.pods
              |> allow [
                "get"
                "list"
              ]
            )
            (core.serviceaccounts |> watch)
            (core "serviceaccounts/token" |> allow [ "create" ])
            (
              [
                apps.daemonsets
                apps.deployments
                apps.statefulsets
              ]
              |> allow [
                "get"
                "list"
                "patch"
                "update"
                "watch"
              ]
            )
            (authn.tokenreviews |> allow [ "create" ])
            (map infisical plurals |> full)
            (
              map (p: infisical "${p}/status") (builtins.filter (p: p != "clustergenerators") plurals)
              |> allow [
                "get"
                "patch"
                "update"
              ]
            )
            (
              map infisical [
                "infisicaldynamicsecretleases"
                "infisicaldynamicsecrets"
                "infisicalpushsecrets"
                "infisicalsecrets"
                "infisicalstaticsecretpushes"
                "infisicalstaticsecrets"
              ]
              |> finalize
            )
          ];
        };

        leaderElectionName = "${name}-leader-election";
        leaderElectionRbac = mkRoleSet scope {
          inherit subjects;
          roles.${leaderElectionName} = grant [
            (coord.leases |> allow [ "create" ])
            # The lease name is the operator's compiled-in LeaderElectionID.
            (
              coord.leases
              |> restrictTo [ "cf2b8c44.infisical.com" ]
              |> allow [
                "get"
                "update"
                "patch"
              ]
            )
            (core.events |> emit)
          ];
        };

        connectionRef = {
          name = self.connection.out.name;
          namespace = ns;
        };

        # The custom resource also requires the default connection: it is
        # applied once the controller runs and Infisical is reachable.
        # Neither kind names the connection, so the requirement is explicit.
        operand =
          part: consumerScope: args:
          self.crds.${part}.out.mkCR consumerScope (
            args
            // {
              requires = (args.requires or [ ]) ++ [ self.connection ];
            }
          );

        # Builder errors go through this instance's `scope.fail` and name
        # the consumer's custom resource in the message.
        crName =
          consumerScope: kind: args:
          "${kind} ${consumerScope.namespaceName}/${args.name}";

        withMetadata = attrs: attrs // { metadata = emptyMetadata // (attrs.metadata or { }); };

        pinTemplateMetadata =
          consumerScope: args:
          let
            spec = args.spec or { };
            what = crName consumerScope "InfisicalSecret" args;
            secretRefs = spec.managedKubeSecretReferences or [ ];
            configMapRefs = spec.managedKubeConfigMapReferences or [ ];
            # A reference without a template gets every synced key, which is
            # the operator's behaviour for a missing template.
            pinTemplate =
              ref:
              ref
              // {
                template =
                  if ref ? template then
                    { metadata = { }; } // ref.template
                  else
                    {
                      includeAllSecrets = true;
                      metadata = { };
                    };
              };
          in
          if spec ? managedSecretReference then
            scope.fail {
              message = "${what} sets managedSecretReference, which upstream is deprecating and rejects alongside managedKubeSecretReferences.";
              fix = "Move it into managedKubeSecretReferences.";
            }
          else if secretRefs == [ ] && configMapRefs == [ ] then
            scope.fail {
              message = "${what} sets no managedKubeSecretReferences or managedKubeConfigMapReferences, so the operator has nowhere to write.";
              fix = "Add one.";
            }
          else
            args
            // {
              spec =
                spec
                // lib.optionalAttrs (secretRefs != [ ]) {
                  managedKubeSecretReferences = map (
                    ref: pinTemplate ({ secretNamespace = consumerScope.namespaceName; } // ref)
                  ) secretRefs;
                }
                // lib.optionalAttrs (configMapRefs != [ ]) {
                  managedKubeConfigMapReferences = map (
                    ref: pinTemplate ({ configMapNamespace = consumerScope.namespaceName; } // ref)
                  ) configMapRefs;
                };
            };

        pinTargets =
          consumerScope: args:
          let
            spec = args.spec or { };
          in
          if (spec.targets or [ ]) == [ ] then
            scope.fail {
              message = "${
                crName consumerScope "InfisicalStaticSecret" args
              } sets no targets, so the operator has nowhere to write.";
              fix = "Add one.";
            }
          else
            args
            // {
              spec = spec // {
                targets = map (
                  target: withMetadata ({ namespace = consumerScope.namespaceName; } // target)
                ) spec.targets;
              };
            };

        # Adds out.secretRef to a built custom resource. `targets` are its
        # Secret targets as { name; namespace; type; }.
        withSecretRefs =
          consumerScope: what: targets: cr:
          let
            names = map (t: t.name) targets;
            listed = lib.concatStringsSep ", " names;
            secretRef =
              {
                name ? null,
                keys,
                type ? null,
              }:
              let
                target =
                  if targets == [ ] then
                    scope.fail {
                      message = "${what} writes no Secret, so its out.secretRef has nothing to reference.";
                      fix = "Add a Secret target.";
                    }
                  else if name == null then
                    if builtins.length targets == 1 then
                      builtins.head targets
                    else
                      scope.fail {
                        message = "out.secretRef of ${what} needs a name, because the custom resource has more than one Secret target.";
                        fix = "Pass name = one of: ${listed}.";
                      }
                  else
                    lib.findFirst (t: t.name == name) (scope.fail {
                      message = "out.secretRef of ${what} names Secret \"${name}\", which is not one of its targets; targets are: ${listed}.";
                    }) targets;
              in
              if target.namespace != consumerScope.namespaceName then
                scope.fail {
                  message = "out.secretRef of ${what} builds a reference in ${consumerScope.namespaceName}; the target ${target.name} is in ${target.namespace}.";
                  fix = "Build the reference from an instance in ${target.namespace}.";
                }
              else
                consumerScope.mkSecretRef {
                  inherit (target) name;
                  inherit keys;
                  type = if type != null then type else target.type;
                  requires = [ cr ];
                };
          in
          cr
          // {
            out = cr.out // {
              inherit secretRef;
            };
          };
      in
      {
        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
        };

        clusterRole = managerRbac.${name};
        clusterRoleBinding = managerRbac."${name}-binding";
        leaderElectionRole = leaderElectionRbac.${leaderElectionName};
        leaderElectionRoleBinding = leaderElectionRbac."${leaderElectionName}-binding";

        # The controller lists every kind at start. Without a CRD its caches
        # never sync and the manager exits.
        # Every kind syncs or generates Secrets from the manager; none runs pods.
        crds = {
          clusterGenerators = scope.mkCRD {
            spec = vendored "clustergenerators";
            holdsData = false;
            controller = self.deployment;
            usesAtLeast = _: { };
          };
          infisicalAuths = scope.mkCRD {
            spec = vendored "infisicalauths";
            holdsData = false;
            controller = self.deployment;
            readiness = condition "IsReady" "True";
            usesAtLeast = _: { };
          };
          infisicalConnections = scope.mkCRD {
            spec = vendored "infisicalconnections";
            holdsData = false;
            controller = self.deployment;
            readiness = condition "IsReady" "True";
            usesAtLeast = _: { };
          };
          # The operator revokes the lease in Infisical when one with the
          # default `revocationPolicy` is deleted. The Secret then holds dead
          # credentials, but nothing stored is lost.
          infisicalDynamicSecretLeases = scope.mkCRD {
            spec = vendored "infisicaldynamicsecretleases";
            holdsData = false;
            controller = self.deployment;
            readiness = condition "LastReconcileStatus" "True";
            usesAtLeast = _: { };
          };
          infisicalDynamicSecrets = scope.mkCRD {
            spec = vendored "infisicaldynamicsecrets";
            holdsData = false;
            controller = self.deployment;
            readiness = condition "Reconcile" "True";
            usesAtLeast = _: { };
          };
          # The operator sets Reconcile to True on an error and to False on
          # success.
          infisicalPushSecrets = scope.mkCRD {
            spec = vendored "infisicalpushsecrets";
            # Deleting a push with `deletionPolicy = "Delete"` removes the
            # secrets it pushed from Infisical.
            holdsData = cr: (cr.spec.deletionPolicy or null) == "Delete";
            controller = self.deployment;
            readiness = condition "Reconcile" "False";
            usesAtLeast = _: { };
          };
          infisicalSecrets = scope.mkCRD {
            spec = vendored "infisicalsecrets";
            holdsData = false;
            controller = self.deployment;
            readiness = condition "ReadyToSyncSecrets" "True";
            usesAtLeast = _: { };
          };
          # The operator sets no IsReady condition on this kind.
          infisicalStaticSecrets = scope.mkCRD {
            spec = vendored "infisicalstaticsecrets";
            holdsData = false;
            controller = self.deployment;
            readiness = condition "LastReconcileStatus" "True";
            usesAtLeast = _: { };
          };
          # The operator starts its push controller with the manager, so the
          # kind must exist before the operator's first reconcile.
          infisicalStaticSecretPushes = scope.mkCRD {
            spec = vendored "infisicalstaticsecretpushes";
            # The CRD defaults `syncOptions.deletionPolicy` to `Delete`, which
            # removes the pushed secrets from Infisical with the object.
            holdsData = cr: (cr.spec.syncOptions.deletionPolicy or "Delete") == "Delete";
            controller = self.deployment;
            readiness = condition "LastReconcileStatus" "True";
            usesAtLeast = _: { };
          };
        };

        deployment = scope.mkDeployment {
          inherit name;
          requires = builtins.attrValues self.crds;
          spec = {
            # Leader election keeps one controller active, so a replacement
            # pod covers "pod" and a standby on another node covers "node".
            replicas = kix.availability.pick availability {
              none = 1;
              pod = 1;
              node = 2;
              zone = 2;
            };
            selector.matchLabels = scope.selectorLabels;
            template.spec = {
              serviceAccount = self.serviceAccount;
              terminationGracePeriodSeconds = 10;
              securityContext = {
                runAsNonRoot = true;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  name = "manager";
                  image = kix.image.ref config.image;
                  imagePullPolicy = config.image.pullPolicy;
                  command = [ "/manager" ];
                  inherit args env;
                  ports = [
                    (kix.port "metrics" metricsPort)
                    (kix.port "health" healthPort)
                  ];
                  livenessProbe = {
                    httpGet = {
                      path = "/healthz";
                      port = "health";
                    };
                    initialDelaySeconds = 15;
                    periodSeconds = 20;
                  };
                  readinessProbe = {
                    httpGet = {
                      path = "/readyz";
                      port = "health";
                    };
                    initialDelaySeconds = 5;
                    periodSeconds = 10;
                  };
                  resources = config.resources;
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                    readOnlyRootFilesystem = true;
                  };
                }
              ];
            };
          };
        };

        metricsService =
          if hasMetrics then
            self.deployment
            |> kix.service.fromWorkload {
              name = metricsServiceName;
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

        # Upstream's chart ships this connection disabled. Kix renders it so
        # that the first deploy proves the operator runs and reaches
        # Infisical.
        #
        # It requires only its CRD, not the Deployment, so on a first deploy
        # it is normally applied before the operator's first reconcile. The
        # operator writes the connection's status with an update that fails
        # when the object changed after its read, ignores metadata-only
        # changes, and retries a success after five minutes. A connection the
        # operator reconciles before the annotation patch `kix deploy` sends
        # after each apply can lose IsReady for longer than the deploy waits.
        # That stays possible when a later deploy changes `address` for a
        # running operator.
        connection =
          if egressProblem != null then
            scope.fail egressProblem
          else
            self.crds.infisicalConnections.out.mkCR scope {
              name = "default";
              spec.address = addr;
            };

        root = {
          resource = self.deployment;
          requires = [
            self.serviceAccount
          ]
          ++ lib.optional hasMetrics self.metricsService
          ++ builtins.attrValues self.crds;
          # The PackageInstance completes once the default connection is
          # ready. Dependents wait through the builders' requirements.
          postHooks = [ self.connection ];

          out = {
            version = kix.image.version config.image;

            crds = {
              ClusterGenerator = self.crds.clusterGenerators;
              InfisicalConnection = self.crds.infisicalConnections;
              InfisicalPushSecret = self.crds.infisicalPushSecrets;
            };

            mkInfisicalSecret =
              consumerScope: args:
              let
                pinned = pinTemplateMetadata consumerScope args;
                targets = map (ref: {
                  name = ref.secretName;
                  namespace = ref.secretNamespace;
                  type = ref.secretType or "Opaque";
                }) (pinned.spec.managedKubeSecretReferences or [ ]);
              in
              withSecretRefs consumerScope (crName consumerScope "InfisicalSecret" args) targets (
                operand "infisicalSecrets" consumerScope pinned
              );

            mkInfisicalStaticSecret =
              consumerScope: args:
              let
                pinned = pinTargets consumerScope args;
                targets = map (t: {
                  inherit (t) name namespace;
                  type = t.secretType or "Opaque";
                }) (builtins.filter (t: (t.kind or null) == "Secret") pinned.spec.targets);
              in
              withSecretRefs consumerScope (crName consumerScope "InfisicalStaticSecret" args) targets (
                operand "infisicalStaticSecrets" consumerScope pinned
              );

            # The connection name carries the dependency on the connection.
            mkInfisicalAuth =
              consumerScope: args:
              self.crds.infisicalAuths.out.mkCR consumerScope (
                args
                // {
                  spec = {
                    infisicalConnectionRef = connectionRef;
                  }
                  // (args.spec or { });
                }
              );

            mkInfisicalDynamicSecret =
              _: _:
              scope.fail {
                message = "there is no InfisicalDynamicSecret builder. The operator copies the custom resource's annotations, Kix's included, onto the lease Secret it creates and has no setting to stop it.";
                fix = "Create InfisicalDynamicSecrets outside Kix.";
              };
          };
        };
      }
    )

    (
      let
        sel = ''namespace="${ns}",service="${metricsServiceName}"'';
        operator = "Infisical operator ${ns}/${name}";
      in
      kix.monitor {
        service = "metricsService";
        port = "metrics";
        alerts = {
          InfisicalOperatorDown = {
            expr = kix.targetDownExpr { selector = sel; };
            "for" = "10m";
            severity = "warning";
            summary = "The Infisical operator is down.";
            description = "No replica of the ${operator} has answered a scrape for 10 minutes. Secrets and ConfigMaps it synced keep their values, but changes made in Infisical do not reach them. Check the operator Deployment in ${ns}.";
          };
          InfisicalOperatorReconcileErrors = kix.reconcileErrorsAlert {
            selector = sel;
            operator = operator;
            summary = "The Infisical operator fails to reconcile its resources.";
            impact = "Secrets or ConfigMaps it manages may be out of date";
            nextStep = "Check the operator logs and the custom resource's conditions for errors such as authentication or connection failures.";
          };
        };
      }
    )
  ];
}
