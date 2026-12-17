# Tests that a resource builder refuses an argument `mkResource` does not
# take with an error that names the builder, the object, and `extra`, and
# that the arguments it does take still build.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };

  # The core and the evaluator loaded so that `kix.fail` returns
  # `{ thrown = <text>; }` in place of the resource it refuses.
  k8sCaught = helpers.loadCaughtFull ../../core { inherit lib; };
  evalCaught = helpers.loadCaughtFull ../../eval {
    inherit lib;
    k8s = k8sCaught;
    self = ../../../..;
    kixlib = helpers.loadCaughtFull ../../vocab { inherit lib; };
  };
  scope = evalCaught.mkScope {
    instanceName = "app";
    namespaceName = "appns";
    namespaceResource = k8sCaught.mkResource {
      apiVersion = "v1";
      kind = "Namespace";
      name = "appns";
      namespace = k8sCaught.clusterScoped;
    };
    clusterDomain = "cluster.local";
  };

  namespaceOf =
    name:
    k8sCaught.mkResource {
      apiVersion = "v1";
      kind = "Namespace";
      inherit name;
      namespace = k8sCaught.clusterScoped;
    };

  # A scope of instance appns/app running package `app`, in a cluster that
  # also has namespace `other`.
  homeScope = evalCaught.mkScope {
    instanceName = "app";
    namespaceName = "appns";
    namespaceResource = namespaceOf "appns";
    namespaces = {
      appns = namespaceOf "appns";
      other = namespaceOf "other";
    };
    packageId = "app";
    clusterDomain = "cluster.local";
  };

  role = {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "Role";
    name = "reader";
  };
  rules = [
    {
      apiGroups = [ "" ];
      resources = [ "pods" ];
      verbs = [ "get" ];
    }
  ];
  workload = {
    name = "web";
    spec = {
      selector.matchLabels.app = "web";
      template.spec.containers = [
        {
          name = "web";
          image = "example.test/web:1";
          resources = {
            requests = {
              cpu = "10m";
              memory = "16Mi";
            };
            limits.memory = "16Mi";
          };
        }
      ];
    };
  };

  # The one error record of a refused builder call.
  refusal =
    resource:
    let
      records = helpers.records resource.thrown;
    in
    if builtins.length records == 1 then
      builtins.head records
    else
      throw "expected one error, got ${builtins.toJSON records}";

  # Whether `resource` was refused for `argument` by `builder`, with a fix
  # that names the `extra` form of the argument.
  refusedFor =
    builder: object: argument: resource:
    let
      r = refusal resource;
    in
    (
      r.instance == "appns/app"
      &&
        r.message
        == "${builder} for ${object} does not accept `${argument}`, so Kix rejected this resource."
      && lib.hasInfix "`extra.${argument} = ...;`" r.fix
      && lib.hasInfix "Resources and out" r.fix
    )
    || throw "unknown argument refusal of ${builder}: ${builtins.toJSON r}";

  # A package whose build returns `parts scope`, in a cluster of its own.
  clusterOf =
    parts:
    mkCluster [
      {
        namespaces.appns = { };
        instances.appns.app.package = {
          meta.version = "test";
          build =
            { scope, ... }:
            let
              built = parts scope;
            in
            built // { root = built.main; };
        };
      }
    ];
in
{
  lib-resource-unknown-argument-mkresource = refusedFor "scope.mkResource" "Role 'reader'" "rules" (
    scope.mkResource (role // { inherit rules; })
  );

  lib-resource-unknown-argument-mkclusterresource =
    refusedFor "scope.mkClusterResource" "ClusterRole 'reader'" "rules"
      (scope.mkClusterResource (role // { kind = "ClusterRole"; } // { inherit rules; }));

  lib-resource-unknown-argument-workloads =
    refusedFor "scope.mkDeployment" "Deployment 'web'" "paused" (
      scope.mkDeployment (workload // { paused = true; })
    )
    && refusedFor "scope.mkStatefulSet" "StatefulSet 'web'" "paused" (
      scope.mkStatefulSet (workload // { paused = true; })
    )
    && refusedFor "scope.mkDaemonSet" "DaemonSet 'web'" "paused" (
      scope.mkDaemonSet (workload // { paused = true; })
    )
    && refusedFor "scope.mkJob" "Job 'web'" "paused" (scope.mkJob (workload // { paused = true; }));

  lib-resource-unknown-argument-cronjob = refusedFor "scope.mkCronJob" "CronJob 'web'" "paused" (
    scope.mkCronJob {
      name = "web";
      paused = true;
      spec = {
        schedule = "0 * * * *";
        jobTemplate.spec = { inherit (workload.spec) template; };
      };
    }
  );

  # scope.mkCR names itself, not the scope.mkResource it calls.
  lib-resource-unknown-argument-mkcr =
    let
      widgets = scope.mkCRDRef {
        controller = null;
        holdsData = false;
        group = "example.com";
        kind = "Widget";
        plural = "widgets";
        version = "v1";
      };
    in
    refusedFor "scope.mkCR" "Widget 'w'" "replicas" (
      scope.mkCR widgets {
        name = "w";
        replicas = 1;
      }
    );

  # A misspelt `kix.service.fromWorkload` argument reaches `scope.mkResource`,
  # which names it. The fix offers `extra` only for a top-level manifest
  # field, so it also fits a misspelling such as `port` for `ports`.
  lib-resource-unknown-argument-from-workload =
    let
      composeCaught = helpers.loadCaughtFull ../../vocab/service.nix { inherit lib; };
      web = scope.mkDeployment (
        lib.recursiveUpdate workload {
          spec.template.spec.containers = [
            (
              builtins.head workload.spec.template.spec.containers
              // {
                ports = [
                  {
                    name = "http";
                    containerPort = 80;
                  }
                ];
              }
            )
          ];
        }
      );
      r = refusal (
        scope.mkResource (
          composeCaught.service.fromWorkload {
            name = "web";
            port = 80;
          } web
        )
      );
    in
    (
      r.message
      == "scope.mkResource for Service 'web' does not accept `port`, so Kix rejected this resource."
      && lib.hasInfix "only if `port` is a top-level Kubernetes manifest field" r.fix
      && lib.hasInfix "Check the spelling of `port`" r.fix
    )
    || throw "fromWorkload unknown argument: ${builtins.toJSON r}";

  # Every unknown argument is named, in name order, and the fix uses the
  # first.
  lib-resource-unknown-argument-lists-all =
    let
      r = refusal (
        scope.mkResource (
          role
          // {
            subjects = [ ];
            roleRef = { };
          }
        )
      );
    in
    (
      lib.hasInfix "scope.mkResource for Role 'reader' does not accept `roleRef`, `subjects`" r.message
      && lib.hasInfix "`extra.roleRef = ...;`" r.fix
    )
    || throw "several unknown arguments: ${builtins.toJSON r}";

  # The refusal stops a real build. Nix's own refusal of an unexpected
  # argument cannot be caught, so it would stop this file instead.
  lib-resource-unknown-argument-fails-build =
    evalFails (
      clusterOf (scope: {
        main = scope.mkResource (role // { inherit rules; });
      })
    )
    && evalFails (
      clusterOf (scope: {
        main = scope.mkDeployment (workload // { paused = true; });
      })
    )
    && evalFails (
      clusterOf (scope: {
        main = scope.mkClusterResource (role // { kind = "ClusterRole"; } // { inherit rules; });
      })
    );

  # A builder refuses an argument it sets itself, instead of overwriting it.
  lib-resource-own-arguments-refused =
    evalFails (
      clusterOf (scope: {
        main = scope.mkResource (role // { namespace = "other"; });
      })
    )
    && evalFails (
      clusterOf (scope: {
        main = scope.mkClusterResource (
          role
          // {
            kind = "ClusterRole";
            clusterDomain = "example.test";
          }
        );
      })
    )
    && evalFails (
      clusterOf (scope: {
        main = scope.mkDeployment (workload // { kind = "StatefulSet"; });
      })
    )
    && evalFails (
      clusterOf (scope: {
        main = scope.mkJob (workload // { apiVersion = "batch/v2"; });
      })
    )
    && evalFails (
      clusterOf (scope: {
        main = scope.mkDeployment (workload // { namespace = "other"; });
      })
    )
    && evalFails (
      clusterOf (scope: {
        main = scope.mkDeployment (workload // { clusterDomain = "example.test"; });
      })
    );

  # The same field under `extra` builds, on a workload builder too, as do
  # arguments `mkResource` takes and `availability`, which the workload
  # builders read themselves.
  lib-resource-known-arguments-build =
    let
      ms = manifests (
        clusterOf (scope: {
          main = scope.mkResource (
            role
            // {
              extra = { inherit rules; };
              labels.tier = "test";
              annotations.note = "kept";
              outputs.answer = "42";
              requires = [ ];
              extraDeps = [ ];
              ownership.cede = [ "rules" ];
            }
          );
          clusterRole = scope.mkClusterResource (
            role
            // {
              kind = "ClusterRole";
              extra = { inherit rules; };
            }
          );
          web = scope.mkDeployment (
            workload
            // {
              availability.max = "none";
              labels.tier = "test";
              extra.metadata.annotations.note = "kept";
            }
          );
        })
      );
    in
    (
      (byName "reader" (ofKind "Role" ms)).rules == rules
      && (byName "reader" (ofKind "ClusterRole" ms)).rules == rules
      && (byName "web" (ofKind "Deployment" ms)).metadata.labels.tier == "test"
      && (byName "web" (ofKind "Deployment" ms)).metadata.annotations.note == "kept"
    )
    || throw "known arguments did not build";

  # An error raised while building into another namespace names the
  # instance that raised it and its package, not an instance in that
  # namespace.
  lib-resource-error-names-home-instance =
    let
      other = homeScope.forNamespace "other";
      unknownArgument = refusal (other.mkDeployment (workload // { paused = true; }));
      noSelector =
        refusal
          (other.mkDeployment (workload // { spec = removeAttrs workload.spec [ "selector" ]; })).rawSelector;
      names = r: r.instance == "appns/app" && r.package == "app";
    in
    (names unknownArgument && names noSelector)
    || throw "errors in scope.forNamespace: ${
      builtins.toJSON [
        unknownArgument
        noSelector
      ]
    }";

  # The name check carries the id it is given, which scope.mkClusterResource
  # passes as K5984, and none when given none, as for namespaced objects.
  # The builders run the check with `seq`, which drops a caught refusal, so
  # the check is called directly.
  lib-resource-name-check-id =
    let
      validators = (helpers.loadCaughtFull ../../scope/validators.nix { inherit lib; }).mkValidators {
        namespaceName = "appns";
        fail = (helpers.caught ../../core/error.nix { inherit lib; }).failFor {
          instance = "appns/app";
        };
        capabilities = { };
      };
      idOf =
        opts:
        (refusal (
          validators.checkResourceName opts {
            kind = "PriorityClass";
            name = "Bad_Name";
          }
        )).id or null;
    in
    (idOf { id = "K5984"; } == "K5984" && idOf { } == null)
    || throw "name check ids: ${
      builtins.toJSON [
        (idOf { id = "K5984"; })
        (idOf { })
      ]
    }";
}
