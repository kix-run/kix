# datadog-operator: the Datadog Operator, which runs the Datadog Agent
# declared as a DatadogAgent custom resource (datadoghq.com).
#
# The package applies the DatadogAgent and DatadogAgentInternal
# CustomResourceDefinitions (crds/, vendored from the operator's release
# tag), the operator's ClusterRole and leader-election Role (rbac/, from
# the same tag), and the operator Deployment. For each DatadogAgent the
# operator writes a DatadogAgentInternal of the same name, and reconciles
# that into the node agent DaemonSet, the Cluster Agent Deployment, their
# Services, ServiceAccounts, RBAC, and the Cluster Agent's token Secret.
# The datadog-agent package writes the DatadogAgent.
#
# The operator watches its own namespace only (WATCH_NAMESPACE, as
# upstream's chart sets it), so a DatadogAgent lives in the operator's
# namespace; datadog-agent refuses another. Its ClusterRole stays
# cluster-wide, as upstream ships it, and grants in every namespace:
#   - create, read, update, and delete on Secrets, ConfigMaps, Services,
#     ServiceAccounts, Pods, Endpoints, and Events;
#   - create on pods/exec and pods/eviction;
#   - get on nodes/proxy and the other kubelet subresources;
#   - `*` on mutating and validating webhook configurations and on
#     APIServices;
#   - create, update, and delete on ClusterRoles, ClusterRoleBindings,
#     Roles, and RoleBindings;
#   - delete on Jobs, and patch on CronJobs, HorizontalPodAutoscalers, and
#     WatermarkPodAutoscalers;
#   - create, update, and delete on every karpenter.sh kind.
# The operator writes the agents' ClusterRoles, and the API server lets a
# role's author grant only permissions it holds, so the role cannot simply
# be cut down to one namespace.
#
# A cluster runs one instance (`conflictsWith`): the definitions are
# cluster-wide, and the ClusterRoles the operator writes for its agents
# are named after the DatadogAgent alone.
#
# Dependencies: none.
#
# Minimal instance:
#
#   instances.datadog.datadog-operator.package =
#     packages.experimental.datadog-operator;
#
# Replicas: one at availability none and pod, two from node up. The
# replicas elect a leader with the Lease datadog-operator-lock
# (cmd/main.go upstream); only the leader reconciles.
#
# Off: the operator's own metrics and events sent to Datadog
# (`-operatorMetricsEnabled`, on upstream, would need an API key in the
# operator), remote configuration, and every controller but DatadogAgent's.
#
# Escape hatches: `extraArgs` (flags from cmd/main.go upstream), `env`, and
# the instance's `partsOverlays`.
#
# `out`:
#   out.crds.DatadogAgent   CRD handle for scope.mkCR.
#   out.operandSelectors.agent crName
#   out.operandSelectors.clusterAgent crName
#                           the labels of a DatadogAgent's node agent and
#                           Cluster Agent pods.
#   out.podSelector         the operator pods' labels.
#   out.release             the operator release.
#   out.version             the operator version `image.tag` names.
#
# Network policy: the operator talks to the API server only; Kix derives
# that from its RBAC. Policy for the agents' pods comes from datadog-agent.
#
# Monitoring: the operator serves metrics on TCP 8080, and the package
# renders no ServiceMonitor or alerts for them. The operator's state shows
# in each DatadogAgent's status, which a deploy waits on, and a crash loop
# shows in the cluster's generic rules.
#
# Limits: DatadogAgentProfile, DatadogMonitor, DatadogMetric, and the other
# datadoghq.com kinds have no definitions here, and their controllers stay
# off. The metrics endpoint is plain HTTP.
#
# Moving to another release: set `release` and the digest of `image`
# (`crane digest registry.datadoghq.com/operator:<release>`), move the tag
# in crds/sources.txt and rbac/sources.txt, run
# `uv run scripts/vendor-crds.py datadog-operator`, read the diff of the
# definitions and roles, and check that datadog-agent still writes fields
# the new DatadogAgent definition has.
#
# Upgrades: the operator keeps no state of its own. A new operator
# reconciles the existing DatadogAgents and restarts their node agents and
# Cluster Agents, because the pods mount a ConfigMap that holds the
# operator's version (<DatadogAgent>-install-info) and their templates
# carry its hash. When the pods change in another way too, the node agents
# can restart twice. The restarts begin once the new operator holds the
# leader lease, which can be after the deploy has finished. To go back,
# deploy the older package.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  # meta.version, the default image.tag, and the tag in crds/sources.txt and
  # rbac/sources.txt.
  release = "1.33.0";

  name = scope.instanceName;
  ns = scope.namespaceName;

  vendored = file: (builtins.fromJSON (builtins.readFile ./crds/${file})).spec;

  podLabels = scope.selectorLabels;

  # cmd/main.go upstream: -metrics-addr and HealthProbeBindAddress.
  metricsPort = 8080;
  healthPort = 8081;

  # The labels the operator puts on a DatadogAgent's pods
  # (GetDefaultLabels in internal/controller/datadogagent/common/utils.go
  # upstream): the DatadogAgent's name and the component.
  operandSelectors =
    let
      of = component: crName: {
        "agent.datadoghq.com/name" = crName;
        "agent.datadoghq.com/component" = component;
      };
    in
    {
      agent = of "agent";
      clusterAgent = of "cluster-agent";
    };

  fieldRef = path: { valueFrom.fieldRef.fieldPath = path; };
in
{
  meta = {
    version = release;
    description = "Datadog Operator: deploys and manages the Datadog Agent and Cluster Agent from DatadogAgent resources";
    owner = "platform";
    defaultAliases = [ "datadogOperator" ];
    # Upstream supports each release on the Kubernetes versions its
    # end-to-end tests run on, from the lowest to the highest. No version
    # outside them is known to fail. Move `supported` with `release`.
    k8s.supported = {
      minVersion = "1.19";
      maxVersion = "1.36";
      source = "the Datadog Operator's installation page (docs/installation.md), which points to the versions in .gitlab/ci/e2e-kubernetes-versions.yml";
    };
    conflictsWith = [
      {
        key = "cluster:datadogOperator";
        reason = "Datadog Operator installs cluster-wide CRDs and creates agent ClusterRoles named without a namespace, so two operator instances could collide";
      }
    ];
  };

  assertions =
    { config, ... }:
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "the CRDs in kix/packages/experimental/datadog-operator/crds and the RBAC roles in kix/packages/experimental/datadog-operator/rbac come from Datadog Operator ${release}";
        fix = "To update this package to another version, follow the instructions at the top of kix/packages/experimental/datadog-operator/default.nix.";
      })
    ];

  options = {
    image = kix.options.image {
      repository = "registry.datadoghq.com/operator";
      tag = release;
      digest = "sha256:75604ab3033a744e9bd4754a03a906721c2c103b7d3b483856be0f743382a630";
      description = "Container image for the Datadog Operator. Its major and minor version must match the CRDs and RBAC roles bundled in this package.";
    };

    resources = kix.options.resources {
      requests = {
        cpu = "50m";
        memory = "128Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
      description = "Resource requests and limits for the `operator` container.";
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "-loglevel=debug" ];
      description = "Extra command-line flags passed to the Datadog Operator (such as `-loglevel=debug`). Kix rejects flags managed by this package: `-metrics-addr`, `-enable-leader-election`, `-datadogAgentEnabled`, `-operatorMetricsEnabled`, `-remoteConfigEnabled`, `-remoteUpdatesEnabled`, and `-supportCilium`.";
    };

    env = kix.options.env // {
      description = "Extra environment variables for the `operator` container. Each value is a string, a `fieldRef` source, or a `secretKeyRef` source naming an external Secret with `kix.untrackedRef`. Kix rejects `WATCH_NAMESPACE`, `POD_NAME`, and `POD_NAMESPACE` (set by this package), as well as `DD_AGENT_WATCH_NAMESPACE`, `DD_API_KEY`, and `DD_APP_KEY`.";
    };
  };

  build = [
    (
      {
        self,
        config,
        ...
      }:
      let
        inherit (scope.rbac) mkClusterRoleSet mkRoleSet;

        subjects = [
          {
            kind = "ServiceAccount";
            name = self.serviceAccount.out.name;
            namespace = ns;
          }
        ];

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            owned = [
              {
                vars = {
                  WATCH_NAMESPACE = fieldRef "metadata.namespace";
                  POD_NAME = fieldRef "metadata.name";
                  POD_NAMESPACE = fieldRef "metadata.namespace";
                };
                from = "the operator pod's metadata (set by this package so the operator identifies itself and watches only its own namespace)";
              }
              {
                names = [
                  "DD_AGENT_WATCH_NAMESPACE"
                  "DD_API_KEY"
                  "DD_APP_KEY"
                ];
                reason = "the operator watches only its own namespace and sends no telemetry to Datadog (pass the Agent API key through deps.apiKey on datadog-agent instead).";
              }
            ];
          } config.env
        );

        # Go's flag package (cmd/main.go upstream), so -flag and --flag are
        # one flag.
        args = kix.mergeArgs {
          inherit scope;
          parser = "go";
          args = [
            {
              flags = [
                "-metrics-addr=:${toString metricsPort}"
                "-enable-leader-election=true"
                "-datadogAgentEnabled=true"
                "-operatorMetricsEnabled=false"
                "-remoteConfigEnabled=false"
                "-remoteUpdatesEnabled=false"
                "-supportCilium=false"
              ];
              reason = "this package manages the operator's metrics port, leader election, enabled controllers, remote configuration, and network policy generation.";
            }
          ];
        } config.extraArgs;
      in
      {
        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
        };

        clusterRole = mkClusterRoleSet scope {
          inherit subjects;
          roles.${name} = (scope.rbac.vendored ./rbac/clusterrole-manager-role.json).rules;
        };

        leaderElectionRole = mkRoleSet scope {
          inherit subjects;
          roles."${name}-leader-election" = (scope.rbac.vendored ./rbac/role-leader-election-role.json).rules;
        };

        # The operator watches both kinds, so both are applied. Deleting a
        # DatadogAgent removes the agents and the objects the operator
        # wrote for them; their data is in Datadog, so neither kind holds
        # any here.
        crds = {
          datadogAgents = scope.mkCRD {
            spec = vendored "datadogagents.datadoghq.com.json";
            controller = self.deployment;
            holdsData = false;
            # The node agents' state: Running once every DaemonSet pod runs
            # the current template and at least one is ready
            # (pkg/condition/condition.go upstream), so a deploy does not
            # wait for every node. The operator reports the generation it
            # acted on only when it keeps ControllerRevisions, which this
            # package leaves off, so right after a spec change the deploy
            # can read the state from before it.
            readiness = {
              path = "/status/agent/state";
              equals = "Running";
              observedGeneration = false;
            };
            # One Cluster Agent pod per replica and a node agent on at
            # least one node.
            usesAtLeast = cr: { pods = (cr.spec.override.clusterAgent.replicas or 1) + 1; };
          };
          datadogAgentInternals = scope.mkCRD {
            spec = vendored "datadogagentinternals.datadoghq.com.json";
            controller = self.deployment;
            holdsData = false;
            # Written by the operator, never by a package.
            usesAtLeast = _: { };
          };
        };

        deployment = scope.mkDeployment {
          inherit name;
          requires =
            builtins.attrValues self.crds
            ++ builtins.attrValues self.clusterRole
            ++ builtins.attrValues self.leaderElectionRole;
          spec = {
            replicas = kix.availability.pick availability {
              none = 1;
              pod = 1;
              node = 2;
              zone = 2;
            };
            selector.matchLabels = podLabels;
            template = {
              metadata.labels = podLabels;
              spec = {
                serviceAccount = self.serviceAccount;
                # Upstream's manifest sets 10. The operator does not release its
                # Lease when it stops, so the next leader waits for it to expire.
                terminationGracePeriodSeconds = 10;
                securityContext = {
                  runAsNonRoot = true;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  (
                    {
                      name = "operator";
                      image = kix.image.ref config.image;
                      inherit env args;
                      ports = [
                        (kix.port "metrics" metricsPort)
                        (kix.port "health" healthPort)
                      ];
                      livenessProbe = {
                        httpGet = {
                          path = "/healthz/";
                          port = "health";
                        };
                        initialDelaySeconds = 15;
                        periodSeconds = 10;
                      };
                      # The operator registers no readiness checks, so it
                      # serves no /readyz; the health check is the only one.
                      readinessProbe.httpGet = {
                        path = "/healthz/";
                        port = "health";
                      };
                      resources = config.resources;
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        capabilities.drop = [ "ALL" ];
                        readOnlyRootFilesystem = true;
                        # The image's USER (Dockerfile upstream).
                        runAsUser = 1001;
                      };
                    }
                    // lib.optionalAttrs (config.image.pullPolicy != null) {
                      imagePullPolicy = config.image.pullPolicy;
                    }
                  )
                ];
              };
            };
          };
        };

        root = {
          resource = self.deployment;
          out = {
            crds.DatadogAgent = self.crds.datadogAgents;
            inherit operandSelectors release;
            version = kix.image.version config.image;
            podSelector = self.deployment.out.selector;
          };
        };
      }
    )
  ];
}
