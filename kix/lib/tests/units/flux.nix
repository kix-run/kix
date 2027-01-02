# Tests for kix/packages/experimental/flux: the names and selectors a takeover
# relies on, the binding to cluster-admin and its multi-tenant form, the
# definitions of the optional controllers, replicas, which deletions count as
# data, network policy, alerts, and the refusals.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  namesOf,
  byName,
  evalFails,
  netpolOn,
  multiZone,
  kixKeys,
  kixlib,
  prometheusStub,
  alertRulesOf,
  ...
}:

let
  fluxPackage = import ../../../packages/experimental/flux;

  core = [
    "helm-controller"
    "kustomize-controller"
    "notification-controller"
    "source-controller"
  ];
  optionalOn = {
    imageReflectorController.enabled = true;
    imageAutomationController.enabled = true;
    sourceWatcher.enabled = true;
  };

  # A package with one Kustomization and one HelmRelease, `spec` merged over
  # each.
  appsPackage =
    { kustomization, helmRelease }:
    {
      meta.description = "Flux objects";
      build =
        {
          self,
          scope,
          flux,
          ...
        }:
        {
          kustomization = scope.mkCR flux.out.crds.Kustomization {
            name = "app";
            spec = {
              interval = "10m";
              sourceRef = {
                kind = "GitRepository";
                name = "app";
              };
            }
            // kustomization;
          };
          helmRelease = scope.mkCR flux.out.crds.HelmRelease {
            name = "app";
            spec = {
              interval = "10m";
              chartRef = {
                kind = "OCIRepository";
                name = "app";
              };
            }
            // helmRelease;
          };
          root = {
            resource = self.kustomization;
            requires = [ self.helmRelease ];
          };
        };
    };

  fluxWith =
    {
      config ? { },
      approve ? {
        clusterAdmin = true;
      },
      availability ? null,
      modules ? [ ],
    }:
    mkCluster (
      [
        {
          instances.flux-system.flux = {
            package = fluxPackage;
            inherit config approve;
          }
          // lib.optionalAttrs (availability != null) { inherit availability; };
        }
      ]
      ++ modules
    );
  msOf = args: manifests (fluxWith args);

  withApps =
    {
      kustomization ? { },
      helmRelease ? { },
    }:
    msOf {
      modules = [ { instances.apps.app.package = appsPackage { inherit kustomization helmRelease; }; } ];
    };

  deployments = ms: lib.sort lib.lessThan (namesOf (ofKind "Deployment" ms));
  argsOf =
    name: ms: (builtins.head (byName name (ofKind "Deployment" ms)).spec.template.spec.containers).args;
  binding = name: ms: byName name (ofKind "ClusterRoleBinding" ms);
  subjectsOf = b: lib.sort lib.lessThan (map (s: "${s.namespace}/${s.name}") b.subjects);
  holdsData = m: (m.metadata.annotations or { }).${kixKeys.holdsData} or "absent";
in
{
  # The names, and one selector label, of Flux's own manifests and of the Helm
  # chart. A Deployment's selector cannot change, so anything else would make
  # a takeover fail.
  flux-deployments-keep-upstream-names-and-selectors =
    let
      ms = msOf { config = optionalOn; };
      ds = ofKind "Deployment" ms;
      wrong = builtins.filter (d: d.spec.selector.matchLabels != { app = d.metadata.name; }) ds;
    in
    (
      wrong == [ ]
      &&
        deployments ms == [
          "helm-controller"
          "image-automation-controller"
          "image-reflector-controller"
          "kustomize-controller"
          "notification-controller"
          "source-controller"
          "source-watcher"
        ]
      && byName "webhook-receiver" (ofKind "Service" ms) != null
    )
    || throw "deployments ${toString (deployments ms)}, wrong selectors ${toString (namesOf wrong)}";

  flux-default-runs-the-four-core-controllers =
    let
      ms = msOf { };
      crds = namesOf (ofKind "CustomResourceDefinition" ms);
    in
    (
      deployments ms == core
      && builtins.length crds == 11
      && !(builtins.any (lib.hasInfix "image.toolkit") crds)
      && !(builtins.elem "artifactgenerators.source.extensions.fluxcd.io" crds)
    )
    || throw "deployments ${toString (deployments ms)}, definitions ${toString crds}";

  flux-optional-controllers-bring-their-definitions =
    let
      crds = namesOf (
        ofKind "CustomResourceDefinition" (msOf {
          config = optionalOn;
        })
      );
    in
    builtins.length crds == 15 || throw (toString crds);

  flux-cluster-admin-needs-approval = evalFails (fluxWith {
    approve = { };
  });

  flux-reconcilers-are-cluster-admin =
    let
      b = binding "cluster-reconciler" (msOf { });
    in
    (
      b.roleRef.name == "cluster-admin"
      &&
        subjectsOf b == [
          "flux-system/helm-controller"
          "flux-system/kustomize-controller"
        ]
    )
    || throw (builtins.toJSON b);

  # No approval is needed, and the binding keeps its name, so the one to
  # cluster-admin does not stay behind.
  flux-multi-tenancy-drops-cluster-admin =
    let
      ms = msOf {
        config.multiTenancy = {
          enabled = true;
          defaultServiceAccount = "deployer";
        };
        approve = { };
      };
      b = binding "cluster-reconciler" ms;
      role = byName b.roleRef.name (ofKind "ClusterRole" ms);
      bound = builtins.any (x: x.roleRef.name == "cluster-admin") (ofKind "ClusterRoleBinding" ms);
      has = name: flag: builtins.elem flag (argsOf name ms);
    in
    (
      !bound
      &&
        role.rules == [
          {
            apiGroups = [ "" ];
            resources = [ "serviceaccounts" ];
            verbs = [ "impersonate" ];
          }
        ]
      && has "kustomize-controller" "--default-service-account=deployer"
      && has "helm-controller" "--default-service-account=deployer"
      && has "kustomize-controller" "--no-remote-bases=true"
      && has "notification-controller" "--no-cross-namespace-refs=true"
      # source-controller has no such flag and would not start with it.
      && !(has "source-controller" "--no-cross-namespace-refs=true")
    )
    || throw (builtins.toJSON { inherit b role; });

  # Flux's guide keeps cluster-admin, for a root Kustomization that names
  # kustomize-controller's ServiceAccount. It needs the approval then.
  flux-multi-tenancy-can-keep-cluster-admin =
    let
      config.multiTenancy = {
        enabled = true;
        clusterAdmin = true;
      };
      ms = msOf { inherit config; };
    in
    (binding "cluster-reconciler" ms).roleRef.name == "cluster-admin"
    && builtins.elem "--default-service-account=default" (argsOf "kustomize-controller" ms)
    && evalFails (fluxWith {
      inherit config;
      approve = { };
    });

  # Any tenant's object could log in to the cloud with it.
  flux-multi-tenancy-refuses-a-controller-identity =
    let
      withIdentity =
        enabled:
        fluxWith {
          config.multiTenancy = {
            inherit enabled;
            clusterAdmin = true;
          };
          modules = [
            (import ../../flavors/eks.nix)
            {
              instances.flux-system.flux.deps.sourceControllerIdentity = kixlib.cloudIdentity.aws {
                roleArn = "arn:aws:iam::111122223333:role/flux";
              };
            }
          ];
        };
    in
    evalFails (withIdentity true) && !(evalFails (withIdentity false));

  # Both controllers refuse source-watcher's artifacts without the gate.
  flux-source-watcher-opens-the-gate =
    let
      gate = "--feature-gates=ExternalArtifact=true";
      on = msOf { config.sourceWatcher.enabled = true; };
      has = ms: name: builtins.elem gate (argsOf name ms);
    in
    has on "kustomize-controller"
    && has on "helm-controller"
    && !(has on "source-controller")
    && !(has (msOf { }) "kustomize-controller");

  # A suspended object never becomes Ready, so the deploy must not wait for it.
  flux-suspended-object-is-not-waited-for =
    let
      readinessOf =
        args:
        (byName "app" (ofKind "Kustomization" (withApps args))).metadata.annotations.${kixKeys.readiness};
      suspended = readinessOf { kustomization.suspend = true; };
      running = readinessOf { };
    in
    (
      lib.hasInfix "/spec/suspend" suspended
      # status.observedGeneration stays behind while an object is suspended.
      && lib.hasInfix ''"observedGeneration":false'' suspended
      && lib.hasInfix "Ready" running
    )
    || throw (builtins.toJSON { inherit suspended running; });

  # The file servers stay at one pod, and the others get a standby.
  flux-replicas-at-zone =
    let
      ms = msOf {
        config = optionalOn;
        availability = "zone";
        modules = [ multiZone ];
      };
      replicas = lib.listToAttrs (
        map (d: lib.nameValuePair d.metadata.name d.spec.replicas) (ofKind "Deployment" ms)
      );
    in
    replicas == {
      source-controller = 1;
      source-watcher = 1;
      helm-controller = 2;
      kustomize-controller = 2;
      notification-controller = 2;
      image-automation-controller = 2;
      image-reflector-controller = 2;
    }
    || throw (builtins.toJSON replicas);

  # Flux deletes what it deployed along with these objects, unless they are
  # suspended or say otherwise.
  flux-deletion-that-removes-workloads-holds-data =
    let
      answers =
        kustomization: helmRelease:
        let
          ms = withApps { inherit kustomization helmRelease; };
        in
        {
          k = holdsData (byName "app" (ofKind "Kustomization" ms));
          h = holdsData (byName "app" (ofKind "HelmRelease" ms));
        };
      deletes = answers { prune = true; } { };
      keeps = answers { } { suspend = true; };
      orphans = answers {
        prune = true;
        deletionPolicy = "Orphan";
      } { };
      suspended = answers {
        prune = true;
        suspend = true;
      } { };
    in
    (
      deletes == {
        k = "true";
        h = "true";
      }
      &&
        keeps == {
          k = "false";
          h = "false";
        }
      && orphans.k == "false"
      && suspended.k == "false"
    )
    || throw (
      builtins.toJSON {
        inherit
          deletes
          keeps
          orphans
          suspended
          ;
      }
    );

  flux-controllers-fetch-artifacts-under-default-deny =
    let
      policies = ofKind "CiliumNetworkPolicy" (msOf {
        modules = [ netpolOn ];
      });
      policy = byName "flux-artifacts" policies;
    in
    (
      policy != null
      && lib.hasInfix "source-controller" (builtins.toJSON policy.spec.egress)
      && lib.hasInfix "9090" (builtins.toJSON policy.spec.ingress)
    )
    || throw (toString (namesOf policies));

  flux-alerts-for-each-controller =
    let
      ms = msOf { modules = [ { instances.monitoring.prometheus.package = prometheusStub; } ]; };
      without = builtins.filter (
        name:
        let
          rules = alertRulesOf "PrometheusRule" name ms;
        in
        rules == null
        ||
          builtins.attrNames rules != [
            "FluxControllerDown"
            "FluxReconcileErrors"
          ]
      ) core;
    in
    without == [ ] || throw "no alerts for ${toString without}";

  flux-refuses-owned-flags =
    evalFails (fluxWith {
      config.sourceController.extraArgs = [ "--storage-path=/elsewhere" ];
    })
    && evalFails (fluxWith {
      config.helmController.extraArgs = [ "--enable-leader-election=false" ];
    })
    && !(evalFails (fluxWith {
      config.helmController.extraArgs = [ "--concurrent=10" ];
    }));

  flux-log-level-can-change =
    let
      args = argsOf "helm-controller" (msOf {
        config.helmController.extraArgs = [ "--log-level=debug" ];
      });
    in
    (builtins.elem "--log-level=debug" args && !(builtins.elem "--log-level=info" args))
    || throw (toString args);

  flux-refuses-an-image-of-another-release =
    evalFails (fluxWith {
      config.sourceController.image = {
        tag = "v1.9.0";
        digest = null;
      };
    })
    && !(evalFails (fluxWith {
      config.sourceController.image = {
        tag = "v1.10.1";
        digest = null;
      };
    }));

  flux-version-is-null-with-another-image =
    let
      versionOf = args: (fluxWith args).instances.flux-system.flux.raw.root.out.version;
      changed = versionOf {
        config.sourceController.image = {
          tag = "v1.10.1";
          digest = null;
        };
      };
    in
    (changed == null && versionOf { } != null) || throw (toString changed);

  flux-image-automation-needs-the-reflector =
    evalFails (fluxWith {
      config.imageAutomationController.enabled = true;
    })
    && !(evalFails (fluxWith {
      config = {
        imageReflectorController.enabled = true;
        imageAutomationController.enabled = true;
      };
    }));

  # Every file that names the release names the same one.
  flux-sources-match-release =
    let
      inherit (import ../../../packages/experimental/flux/release.nix) release;
      urls =
        file:
        builtins.filter (lib.hasPrefix "https://") (
          lib.splitString "\n" (
            builtins.readFile (../../../packages/experimental/flux + "/${file}/sources.txt")
          )
        );
      stale = builtins.filter (u: !(lib.hasInfix "/${release}/" u)) (urls "crds" ++ urls "rbac");
    in
    stale == [ ] || throw "not at ${release}: ${toString stale}";
}
