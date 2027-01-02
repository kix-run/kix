# flux: the Flux controllers, which keep a cluster in step with Git
# repositories, OCI artifacts, and Helm charts.
#
# Runs source-controller, kustomize-controller, helm-controller, and
# notification-controller. `imageReflectorController.enabled`,
# `imageAutomationController.enabled`, and `sourceWatcher.enabled` add the
# three optional ones. Installs the CustomResourceDefinitions of the
# controllers that run, their roles, and the Services source-controller,
# notification-controller, and webhook-receiver.
#
# Dependencies:
#   prometheus (optional)            metrics Services, ServiceMonitors, and
#                                    the alerts below.
#   gateway or ingressNginx (optional)
#                                    a route to the webhooks of Receiver
#                                    objects, only when `ingress.host` is set.
#   <controller>Identity (optional)  a cloud identity (`kix.cloudIdentity.aws`,
#                                    `gcp`, or `azure`) for one controller's
#                                    ServiceAccount, such as
#                                    `sourceControllerIdentity` for a registry
#                                    or bucket, or `kustomizeControllerIdentity`
#                                    for a KMS key that decrypts SOPS files.
#   priorityClass (optional)         a PriorityClass for the controllers. Flux's
#                                    manifests use `system-cluster-critical`.
#
# Minimal instance:
#
#   instances.flux-system.flux = {
#     package = packages.experimental.flux;
#     approve.clusterAdmin = true;
#   };
#
# A cluster runs one instance (`onePerCluster`). Its objects carry the names
# of Flux's own manifests (`source-controller`, `crd-controller`, and so on),
# which the `flux` command and a takeover need.
#
# Flux's own objects: build a GitRepository or Kustomization with
# `scope.mkCR flux.out.crds.Kustomization { ... }`, or write it with any other
# tool. A deploy waits until such an object is Ready. Flux does not report a
# suspended object as Ready again, so after `flux suspend`, set
# `spec.suspend = true` in the build too, and the deploy does not wait. Kix and
# Flux must not manage the same object: each would undo what the other writes.
#
# Deleting: Kix never deletes a CustomResourceDefinition by itself, because
# that deletes every object of its kind. Deleting a Kustomization with
# `prune: true`, or a HelmRelease, makes Flux delete what it deployed, unless
# the object is suspended first. The plan marks both kinds as holding data.
#
# Rights: kustomize-controller and helm-controller are bound to cluster-admin,
# as in Flux's own manifests, and the cluster approves that in `approve`. With
# `multiTenancy.enabled` they lose it and act as the ServiceAccount that a
# Kustomization or HelmRelease names, or as
# `multiTenancy.defaultServiceAccount` of its namespace, and no object may refer
# to another namespace. Give those ServiceAccounts their rights first.
# `multiTenancy.clusterAdmin = true` keeps the binding, as Flux's guide does, for
# a root Kustomization with `serviceAccountName: kustomize-controller`. From Flux
# 2.10 on, a Flux object that logs in to a cloud with a ServiceAccount of its own
# needs the ClusterRole in the release notes of Flux v2.10.0.
#
# Replicas: source-controller and source-watcher always run one pod, because
# another would never report ready. They keep their files in the pod, and fetch
# them again after a restart. What Flux has deployed runs on meanwhile. The
# other controllers get a second pod at availability `node` and `zone`. Both
# pods of notification-controller take events, so a message can arrive twice.
#
# Taking over an installation by the Helm chart `flux2`, and the versions that
# must run before this one:
# docs/src/content/docs/how-to/adopt-existing-resources/take-over-a-flux-installation.mdx
#
# Network policy: the controllers reach each other, the API server, and
# addresses outside the cluster on TCP 443 and 22. A source, registry, or chat
# server on another port needs a `networkPolicy.platformIntents` entry. Every
# controller may use both ports, because an intent covers the instance. For a
# server inside the cluster, build the source with `scope.mkCR` and the
# server's `out.fqdn`, and Kix opens the way to it.
#
# Alerts, with a prometheus dependency and `metrics.enabled`, one
# PrometheusRule per controller:
#   FluxControllerDown (warning)    a controller has not answered a scrape for
#                                   10 minutes.
#   FluxReconcileErrors (warning)   more than a tenth of a controller's
#                                   reconciliations fail, such as when it
#                                   cannot reach a server.
# They do not report a single broken object. kustomize-controller and
# helm-controller do not count a failed build, apply, or upgrade as an error, and
# Flux has no metric for an object that is not Ready. Objects in the build are
# in `kix_custom_resource_ready` of the kube-state-metrics package. For others,
# use its `customResources` option or Flux's own Alert objects.
#
# `out`:
#   out.crds.<Kind>   for `scope.mkCR`, for the kinds of the enabled
#                     controllers.
#   out.version       the Flux release, or null when a controller runs another
#                     image than that of the release.
#
# Escape hatches: `extraArgs` and `env` of each controller, and the instance's
# `partsOverlays`, such as for a mounted CA certificate. The flags for leader
# election, events, storage, and ports are refused.
#
# Upgrades: a cluster that has run an older Flux may still list an API version
# as stored that Flux has dropped. Kubernetes then refuses the new definition,
# and `kix deploy` stops in its dry run. The takeover page has the cure.
#
# Limits: a standby was not tested under load. SPIFFE between the controllers
# needs its flags in `extraArgs` and a volume in `partsOverlays`.
#
# root = the source-controller Deployment.

{
  lib,
  kix,
  ...
}:
let
  inherit (import ./release.nix) release controllers;
in
{
  meta = {
    version = release;
    description = "Flux, which keeps a cluster in step with Git repositories, OCI artifacts, and Helm charts";
    owner = "platform";
    defaultAliases = [ "flux" ];
    onePerCluster = "Flux watches every namespace, so two would act on the same objects.";
    annotationDomains = [ "toolkit.fluxcd.io" ];
    # The release notes of v2.10.0 ask for 1.35.2, 1.36.1, or 1.37.0 and later,
    # and name no upper bound. The installation guide says that older versions
    # may work, so none is refused.
    k8s.supported = {
      minVersion = "1.35.2";
      source = "the Kubernetes compatibility table in the release notes of Flux v2.10.0";
    };
    # Git hosts, registries, chart repositories, buckets, KMS, and chat
    # servers. They are named in Flux's objects.
    network.intents.sources.egress = [
      {
        to = "world";
        ports = [
          {
            port = 443;
            protocol = "TCP";
          }
          {
            port = 22;
            protocol = "TCP";
          }
        ];
      }
    ];
  };

  options =
    lib.mapAttrs (
      _: c:
      {
        image = kix.options.image {
          repository = "ghcr.io/fluxcd/${c.name}";
          inherit (c) tag digest;
          description = "Image of ${c.name}, which ${c.what}. Its major.minor must be that of Flux ${release}.";
        };
        # From the install manifest at the release.
        resources = kix.options.resources {
          requests = {
            cpu = c.cpuRequest;
            memory = "64Mi";
          };
          limits = {
            cpu = "1";
            memory = "1Gi";
          };
        };
        extraArgs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [
            "--concurrent=10"
            "--log-level=debug"
          ];
          description = "Flags for ${c.name}, after the package's own.";
        };
        inherit (kix.options) env;
      }
      // lib.optionalAttrs (c.optional or false) {
        enabled = lib.mkEnableOption "${c.name}, which ${c.what}";
      }
    ) controllers
    // {
      multiTenancy = {
        enabled = lib.mkEnableOption "Flux's multi-tenancy lockdown. kustomize-controller and helm-controller act as the ServiceAccount each object names, objects cannot refer to other namespaces, and Kustomizations cannot use remote bases";
        clusterAdmin = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Keep kustomize-controller and helm-controller bound to cluster-admin with `multiTenancy.enabled`, as Flux's guide does. An object in their own namespace that names one of their ServiceAccounts, such as a root Kustomization with `serviceAccountName: kustomize-controller`, then has full rights. Without `multiTenancy.enabled` they always have them.";
        };
        defaultServiceAccount = lib.mkOption {
          type = lib.types.str;
          default = "default";
          description = "ServiceAccount that Flux acts as, in the namespace of a Kustomization or HelmRelease that names none. Used only with `multiTenancy.enabled`.";
        };
      };
      ingress = kix.options.ingress;
      metrics = kix.options.monitor;
    };

  # The definitions and roles come from `release`.
  assertions =
    { config, ... }:
    lib.mapAttrsToList (
      key: c:
      kix.image.checkRelease {
        inherit (config.${key}) image;
        option = "${key}.image";
        release = c.tag;
        reason = "the definitions and roles in kix/packages/experimental/flux come from Flux ${release}, which ships ${c.name} ${c.tag}";
        fix = "To move this package to another Flux release, change release.nix in kix/packages/experimental/flux and the tag in crds/sources.txt and rbac/sources.txt, and then run uv run scripts/vendor-crds.py flux.";
      }
    ) controllers
    ++ [
      {
        assertion = !config.imageAutomationController.enabled || config.imageReflectorController.enabled;
        message = "imageAutomationController is enabled without imageReflectorController, which finds the image tags that it commits.";
        fix = "Set `imageReflectorController.enabled = true` as well.";
        option = "imageReflectorController.enabled";
      }
    ];

  build = [
    ./crds.nix
    ./rbac.nix
    ./controllers.nix

    (
      {
        self,
        config,
        lib,
        ...
      }:
      {
        root = {
          resource = self.sourceController;
          requires = map (key: self.${key} or null) (builtins.attrNames controllers) ++ [
            self.sourceService
            self.notificationService
            self.watcherService
            self.service
            self.artifactPolicy
            self.viewRole
            self.editRole
          ];
          out = {
            # The controllers' tags do not name the release, so it is known only
            # while every one runs the image of the release.
            version =
              if
                lib.all (key: config.${key}.image.tag == controllers.${key}.tag) (builtins.attrNames controllers)
              then
                lib.removePrefix "v" release
              else
                null;
            inherit (self) crds;
          };
        };
      }
    )

    # A Receiver's address holds a token, but the route is still public, so it
    # exists only when the instance names its host.
    (kix.expose {
      service = "service";
      deriveHost = false;
    })
  ]
  ++ lib.mapAttrsToList (
    key: c:
    {
      self,
      config,
      scope,
      lib,
      prometheus ? null,
      ...
    }@args:
    let
      selector = ''namespace="${scope.namespaceName}",service="${c.name}-metrics"'';
      where = "Deployment ${scope.namespaceName}/${c.name}";
    in
    if config.${key}.enabled or true then
      kix.monitor {
        name = c.name;
        service = "${key}MetricsService";
        monitorPart = "${key}Monitor";
        rulesPart = "${key}Alerts";
        alerts = {
          FluxControllerDown = {
            expr = kix.targetDownExpr { inherit selector; };
            "for" = "10m";
            severity = "warning";
            summary = "${c.name} is down.";
            description = "${c.name} in namespace ${scope.namespaceName} has not answered a scrape for 10 minutes. It ${c.what}, and that stops while it is down. What Flux has deployed keeps running. Check ${where}.";
          };
          FluxReconcileErrors = kix.reconcileErrorsAlert {
            inherit selector;
            operator = "${c.name} in namespace ${scope.namespaceName}";
            summary = "${c.name} fails to reconcile objects.";
            impact = "changes to those objects may not reach the cluster";
            nextStep = "Run `flux get all --all-namespaces --status-selector ready=false` to find the objects, and read the log of ${where}.";
          };
        };
      } args
    else
      { }
  ) controllers;
}
