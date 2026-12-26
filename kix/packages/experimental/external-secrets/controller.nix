# External Secrets Operator CRDs, controller RBAC, and controller Deployment.

{
  self,
  config,
  scope,
  lib,
  kix,
  availability,
  prometheus ? null,
  controllerCredentials ? null,
  ...
}:

let
  c = import ./common.nix { inherit lib kix scope; };
  inherit (c)
    name
    ns
    ports
    controllerLeaseName
    controllerLabels
    podSecurityContext
    containerSecurityContext
    subjectsFor
    metricsServiceFor
    crdDocs
    crdSpecs
    kindOf
    pluralOf
    isGenerator
    holdsDataOf
    storeKinds
    readyKinds
    ;

  credentials = c.controllerCredentialsOf controllerCredentials;

  hasMetrics = config.metrics.enabled && prometheus != null;

  inherit (scope.rbac)
    group
    core
    grant
    full
    watch
    finalize
    allow
    emit
    restrictTo
    mkClusterRoleSet
    mkRoleSet
    ;
  es = group "external-secrets.io" [ ];
  generators = group "generators.external-secrets.io" [ ];
  coord = group "coordination.k8s.io" [ "leases" ];

  # The controller parses flags with cobra and pflag (cmd/controller/root.go
  # upstream).
  controllerArgs = kix.mergeArgs {
    inherit scope;
    parser = "gnu";
    args = [
      {
        flags = [ "--enable-leader-election=true" ];
        reason = "leader election keeps one controller active when multiple replicas run.";
      }
      {
        flags = [ "--metrics-addr=:${toString ports.metrics}" ];
        reason = "the container's metrics port and the metrics Service use port ${toString ports.metrics}.";
      }
      {
        flags = [ "--live-addr=:${toString ports.controllerHealth}" ];
        reason = "the liveness and readiness probes use port ${toString ports.controllerHealth}.";
      }
      {
        names = [ "--leader-election-id" ];
        reason = "the leader-election Role only grants access to Lease \"${controllerLeaseName}\".";
      }
      {
        names = [ "--metrics-secure" ];
        reason = "the ServiceMonitor scrapes metrics over plain HTTP.";
      }
      {
        names = [ "--metrics-auth" ];
        reason = "the ServiceMonitor scrapes metrics without a token, and the controller's RBAC does not grant TokenReview permissions.";
      }
    ];
  } config.extraArgs;

  # From deploy/charts/external-secrets/templates/rbac.yaml at the
  # release tag, with every reconciler and openshiftFinalizers enabled
  # (the chart defaults). The controller sets owner references with
  # blockOwnerDeletion, which the OwnerReferencesPermissionEnforcement
  # admission plugin allows only with update on the owner's
  # finalizers subresource.
  controllerRbac = mkClusterRoleSet scope {
    subjects = subjectsFor self.serviceAccount;
    roles."${name}-controller" = grant [
      (
        map es [
          "externalsecrets"
          "pushsecrets"
        ]
        |> full
      )
      (
        map es [
          "clusterexternalsecrets"
          "clusterpushsecrets"
          "clustersecretstores"
          "secretstores"
        ]
        |> allow [
          "get"
          "list"
          "watch"
          "update"
          "patch"
        ]
      )
      (
        map (p: es "${p}/status") [
          "clusterexternalsecrets"
          "clusterpushsecrets"
          "clustersecretstores"
          "externalsecrets"
          "pushsecrets"
          "secretstores"
        ]
        |> allow [
          "get"
          "update"
          "patch"
        ]
      )
      (
        map es [
          "clusterexternalsecrets"
          "clusterpushsecrets"
          "clustersecretstores"
          "externalsecrets"
          "pushsecrets"
          "secretstores"
        ]
        |> finalize
      )
      (
        generators "generatorstates"
        |> allow [
          "get"
          "list"
          "watch"
          "create"
          "update"
          "patch"
          "delete"
          "deletecollection"
        ]
      )
      (
        map (s: generators (pluralOf s)) (
          builtins.filter (s: isGenerator s && kindOf s != "GeneratorState") crdSpecs
        )
        |> watch
      )
      (
        [
          core.serviceaccounts
          core.configmaps
        ]
        |> watch
      )
      # Releases before 3.0 set a finalizer on each namespace a
      # ClusterExternalSecret selected. The 3.x controller removes those
      # finalizers with a patch, and upstream drops that cleanup in 4.0.
      (
        core.namespaces
        |> allow [
          "get"
          "list"
          "watch"
          "patch"
        ]
      )
      (core.secrets |> full)
      (core "serviceaccounts/token" |> allow [ "create" ])
      (core.events |> emit)
    ];
  };

  controllerLeaderRbac = mkRoleSet scope {
    subjects = subjectsFor self.serviceAccount;
    roles."${name}-leader-election" = grant [
      (coord.leases |> allow [ "create" ])
      (
        coord.leases
        |> restrictTo [ controllerLeaseName ]
        |> allow [
          "get"
          "update"
          "patch"
        ]
      )
    ];
  };
in
{
  # A store that sets no `auth` calls its cloud as the identity bound here
  # (the AWS SDK's default chain, Google's application default credentials,
  # or an Azure store with `authType: WorkloadIdentity`). The workload
  # builder stamps the controller pods, so a changed identity restarts them.
  serviceAccount =
    {
      apiVersion = "v1";
      kind = "ServiceAccount";
      inherit name;
    }
    |> credentials.bind
    |> scope.mkResource;

  controllerClusterRole = controllerRbac."${name}-controller";
  controllerClusterRoleBinding = controllerRbac."${name}-controller-binding";
  leaderElectionRole = controllerLeaderRbac."${name}-leader-election";
  leaderElectionRoleBinding = controllerLeaderRbac."${name}-leader-election-binding";

  # The controller lists every kind at start, generators included.
  # The vendored label `external-secrets.io/component: controller` is
  # what the cert-controller's partial cache selects definitions by.
  crds = builtins.listToAttrs (
    map (
      doc:
      lib.nameValuePair (pluralOf doc.spec) (
        scope.mkCRD (
          {
            inherit (doc) spec;
            labels = doc.metadata.labels or { };
            # Every custom resource waits for the webhook check.
            crRequires = [ self.webhookCheck ];
            # It reconciles the stores and secrets, and reads the generators.
            controller = self.deployment;
            holdsData = holdsDataOf.${kindOf doc.spec};
            # Stores, secrets, and generators are reconciled by the
            # controller pods; none of them runs pods of its own.
            usesAtLeast = _: { };
          }
          // lib.optionalAttrs (builtins.elem (kindOf doc.spec) readyKinds) {
            # The controller reconciles these kinds and reports their Ready
            # condition.
            readiness.condition = {
              type = "Ready";
              status = "True";
            };
          }
          # The controller pods, in this namespace, dial the provider
          # a store names, so a Service address in a store's spec
          # opens their egress to it and its ingress from them.
          // lib.optionalAttrs (builtins.elem (kindOf doc.spec) storeKinds) {
            factBehavior = {
              endpoint = "terminate";
              podSelector = controllerLabels;
              podNamespace = ns;
            };
          }
        )
      )
    ) crdDocs
  );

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
      selector.matchLabels = controllerLabels;
      template.spec = {
        serviceAccount = self.serviceAccount;
        # The controller holds no connections that need draining.
        terminationGracePeriodSeconds = 30;
        securityContext = podSecurityContext;
        containers = [
          {
            name = "external-secrets";
            image = kix.image.ref config.image;
            imagePullPolicy = config.image.pullPolicy;
            args = controllerArgs;
            env = kix.mkEnvVars (kix.mergeEnv { inherit scope; } config.env);
            ports = [
              (kix.port "metrics" ports.metrics)
              (kix.port "live" ports.controllerHealth)
            ];
            livenessProbe = {
              httpGet = {
                path = "/healthz";
                port = "live";
              };
              initialDelaySeconds = 10;
              periodSeconds = 10;
            };
            readinessProbe = {
              httpGet = {
                path = "/readyz";
                port = "live";
              };
              initialDelaySeconds = 5;
              periodSeconds = 10;
            };
            resources = config.resources;
            securityContext = containerSecurityContext;
          }
        ];
      };
    };
  };

  controllerMetricsService = metricsServiceFor hasMetrics self.deployment controllerLabels;
}
