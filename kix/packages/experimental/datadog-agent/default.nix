# datadog-agent: a DatadogAgent custom resource, from which the Datadog
# Operator runs the Datadog Agent on every node and the Datadog Cluster
# Agent, sending metrics, events, and optionally logs and traces to Datadog.
#
# The package writes the DatadogAgent and the network policies for the
# pods the operator creates from it. The operator writes, in this
# namespace: the node agent DaemonSet `<instance>-agent` (the core agent,
# which also runs the process checks, and with `apm.enabled` a
# trace-agent), the Cluster Agent Deployment `<instance>-cluster-agent`
# and its Service on TCP 5005, the local Service `<instance>-agent` with
# `internalTrafficPolicy: Local`, and their ServiceAccounts and RBAC.
#
# Dependencies:
#   datadogOperator (required)    a datadog-operator instance in this
#                                 namespace; the operator watches its own
#                                 namespace only.
#   apiKey (required)             a secret with key `api-key`, the Datadog
#                                 API key the agents send with every
#                                 payload.
#   clusterAgentToken (required)  a secret with key `token`, at least 32
#                                 characters (pkg/api/security/security.go
#                                 in the Agent upstream), that the node
#                                 agents present to the Cluster Agent. The
#                                 package names it in
#                                 `global.clusterAgentTokenSecret`, so the
#                                 operator generates no token of its own:
#                                 a generated one would sit in the
#                                 DatadogAgent's status, which Kix's
#                                 snapshots and plans show unredacted.
#   priorityClass (optional)      a priority-class instance; the node
#                                 agents run at its class, so the scheduler
#                                 makes room for them on a full node. Wire
#                                 it with deps.priorityClass =
#                                 ref.<ns>.<name>.
# Each secret is a `secret`, or a `secret-ref` for a Secret another tool
# writes. The agents read both values once at start. A changed `secret`
# rolls their pods through a `checksum/` annotation on the pod templates.
# A changed `secret-ref` Secret does not: the agents keep the old values
# until their pods restart. Reloader cannot help, because the operator
# writes the DaemonSet and Deployment and Kix cannot annotate them.
#
# Minimal instance:
#
#   instances.datadog = {
#     datadog-operator.package = packages.experimental.datadog-operator;
#     datadog-api-key = {
#       package = packages.secret-ref;
#       aliases = [ "apiKey" ];
#       config.keys = [ "api-key" ];
#     };
#     datadog-cluster-agent-token = {
#       package = packages.secret;
#       aliases = [ "clusterAgentToken" ];
#       config.source = ./secrets/datadog-cluster-agent-token.sops.yaml;
#       config.keys = [ "token" ];
#     };
#     datadog = {
#       package = packages.experimental.datadog-agent;
#       config = {
#         site = "datadoghq.eu";
#         clusterName = "production";
#       };
#     };
#   };
#
# clusters/test-datadog-agent.nix evaluates the same wiring with `secret`
# instances holding `stringData`.
#
# One instance per cluster serves every namespace (`meta.scope`): an
# application finds it by the `datadogAgent` alias, and the node agents on
# each node take its data. The node agents also read the `ad.datadoghq.com`
# Autodiscovery annotations of every pod (`meta.annotationDomains`), so a
# cluster runs one DatadogAgent.
#
# Defaults that differ from the operator's: the admission controller is
# off, because it rewrites pods as the API server admits them, so what runs
# would differ from the build Kix compiled and checked; instrument
# workloads in their own definitions instead. Remote configuration is off,
# so Datadog cannot change the agents' settings from outside the build.
# The orchestrator explorer, the external metrics server, and service
# discovery (which runs system-probe with SYS_ADMIN) are off. The trace and
# DogStatsD receivers listen only on the pod network, without a host port
# or a Unix socket on the host, and stay off until `apm.enabled` and
# `dogstatsd.enabled`, because both accept unauthenticated data from any
# pod that reaches them. Upstream's process discovery and live container
# collection stay on; process discovery sends the command line of every
# process on each host to Datadog.
#
# The Cluster Agent runs two replicas from availability `node` up. Its
# override carries the spread for the availability level, the operator's
# PodDisruptionBudget, and at `node` and `zone` a rollout that starts no
# surge pod, as Kix derives for the Deployments it renders. An
# `extraSpec.override.clusterAgent` that lets the replicas share a node or
# zone, or that starts surge pods there, stops the build.
#
# Applications send to `out.dogstatsdHost` and `out.traceUrl`. A package
# that reads them gets the network policy that lets its pods reach the
# node agents. DogStatsD over UDP carries no client identity, so a client
# sets `DD_ENTITY_ID` (its pod UID) for Datadog to tag its metrics with the
# pod's tags.
#
# The node agents run as root with the host's /proc, cgroups, pod logs, and
# /var/run mounted (`scope.createdPods`). /var/run holds the container runtime's
# socket, and access to it is equivalent to root on the node.
#
# Kubelet: the node agents read their own node's kubelet on TCP 10250 and
# verify its serving certificate. A cluster whose kubelets serve a
# self-signed certificate (kind) sets
# `extraSpec.global.kubelet.tlsVerify = false`.
#
# Network policy: the operator creates the pods, so the package writes
# their policies (`<instance>-agent-egress`, `<instance>-cluster-agent-egress`,
# and `<instance>-cluster-agent-ingress`): DNS, the API server, the Datadog
# intake for every site on TCP 443 to any address (an intent cannot name
# hosts), TCP 5005 (the Cluster Agent's API) and 5000 (its metrics, for
# the datadog_cluster_agent check) from the node agents to the Cluster
# Agent, and TCP 5005 between Cluster Agent replicas. The node agents also reach the node's
# kubelet on TCP 10250, and NTP servers on UDP 123 for the Agent's ntp
# check, which reports the node's clock offset. Where Kix writes standard
# NetworkPolicy (GKE, EKS), the kubelet rule opens port 10250 on every node
# in `cluster.network.nodeCidrs`. Cloud metadata endpoints (link-local
# addresses such as 169.254.169.254) stay closed, so the agents report no
# cloud instance ID or cloud hostname among a host's aliases, and Datadog
# may list a node apart from the host its cloud integration reports.
# Checks the agents run against other pods (Autodiscovery annotations,
# cluster checks) need egress the package does not grant; add a policy for
# each.
#
# `out`:
#   out.version         the Agent version `image.tag` names
#   out.dogstatsdHost   the local Service's FQDN, or null when
#                       `dogstatsd.enabled` is false
#   out.dogstatsdPort   8125, or null when `dogstatsd.enabled` is false
#   out.traceUrl        `http://<local Service FQDN>:8126`, or null when
#                       `apm.enabled` is false
#   out.extraImages     the Agent and Cluster Agent images, which only the
#                       operator's pod templates name
#
# Escape hatches: `extraSpec`, merged over the DatadogAgent spec, and the
# instance's `partsOverlays`.
#
# Monitoring: the agents report their own health to Datadog (the
# `datadog.agent.up` and `datadog.cluster_agent.up` service checks), so the
# package renders no ServiceMonitor or alerts. A deploy waits until the
# operator reports the node agents `Running`: every pod runs the current
# template and at least one is ready.
#
# Limits: the Cluster Agent is leader-elected, one replica at `none` and
# `pod`, two from `node` up. When the leader stops without releasing its
# Lease, a follower takes over once the 60-second lease runs out
# (pkg/util/kubernetes/apiserver/leaderelection in the Agent upstream);
# until then no cluster checks are handed out and no events are collected.
# Both images must come from one registry, because the operator takes one
# registry for every image (`global.registry`). Cluster check runners are
# not supported, because the package writes no policy for their pods.
# Windows nodes are not supported.
#
# Upgrades: the agents keep no state but the log read positions on the
# host, and a newer or older Agent continues from them. To go back, deploy
# the older package version.

{
  scope,
  lib,
  kix,
  availability,
}:
let
  release = "7.87.0";
  name = scope.instanceName;
  ns = scope.namespaceName;

  # The DatadogAgent fields this package writes are those of this operator
  # release.
  operatorRelease = "1.33";

  clusterAgentPort = 5005;
  # The Cluster Agent's metrics, which the node agents read for the
  # datadog_cluster_agent check the operator configures on its pods.
  clusterAgentMetricsPort = 5000;
  dogstatsdPort = 8125;
  tracePort = 8126;
  kubeletPort = 10250;
  intakePort = 443;
  ntpPort = 123;

  # The sites Datadog runs (docs.datadoghq.com, "Getting Started with
  # Datadog Sites").
  sites = [
    "datadoghq.com"
    "us3.datadoghq.com"
    "us5.datadoghq.com"
    "datadoghq.eu"
    "ap1.datadoghq.com"
    "ap2.datadoghq.com"
    "ddog-gov.com"
  ];

  # pkg/util/kubernetes/clustername/clustername.go in the Agent upstream
  # ignores a cluster name that does not match this.
  clusterNamePattern = "([a-z0-9]([a-z0-9_-]*[a-z0-9])?\\.)*([a-z0-9]([a-z0-9_-]*[a-z0-9])?)";

  tcp = port: {
    inherit port;
    protocol = "TCP";
  };

  # The operator assembles each image from one registry and a name and tag
  # (pkg/images/images.go upstream) and has no field for a digest, so the
  # digest rides on the tag. Its checks of the Agent's version ignore the
  # digest (pkg/utils/version.go upstream).
  registryOf = image: builtins.dirOf image.repository;
  imageSpec =
    image:
    {
      name = builtins.baseNameOf image.repository;
      tag = image.tag + lib.optionalString (image.digest != null) "@${image.digest}";
    }
    // lib.optionalAttrs (image.pullPolicy != null) { inherit (image) pullPolicy; };

  # The spec paths the package writes. `extraSpec` may not set them.
  locked = [
    [
      "global"
      "site"
    ]
    [
      "global"
      "clusterName"
    ]
    [
      "global"
      "tags"
    ]
    [
      "global"
      "registry"
    ]
    [
      "global"
      "credentials"
    ]
    [
      "global"
      "networkPolicy"
    ]
    [
      "features"
      "admissionController"
      "enabled"
    ]
    [
      "features"
      "apm"
      "enabled"
    ]
    [
      "features"
      "apm"
      "hostPortConfig"
    ]
    [
      "features"
      "apm"
      "unixDomainSocketConfig"
    ]
    [
      "features"
      "dogstatsd"
      "hostPortConfig"
    ]
    [
      "features"
      "dogstatsd"
      "unixDomainSocketConfig"
    ]
    [
      "features"
      "dogstatsd"
      "nonLocalTraffic"
    ]
    [
      "features"
      "logCollection"
      "enabled"
    ]
    [
      "override"
      "nodeAgent"
      "image"
    ]
    [
      "override"
      "nodeAgent"
      "tolerations"
    ]
    [
      "override"
      "nodeAgent"
      "priorityClassName"
    ]
    [
      "override"
      "nodeAgent"
      "hostNetwork"
    ]
    [
      "override"
      "clusterAgent"
      "image"
    ]
    [
      "override"
      "clusterAgent"
      "replicas"
    ]
    [
      "override"
      "clusterAgent"
      "hostNetwork"
    ]
    [
      "global"
      "clusterAgentToken"
    ]
    [
      "global"
      "clusterAgentTokenSecret"
    ]
    [
      "override"
      "nodeAgent"
      "containers"
      "agent"
      "env"
    ]
  ];

  # Variables the package sets or the dependencies own, refused in the
  # component-level `env` lists of `extraSpec.override`.
  ownedEnv = [
    "DD_USE_DOGSTATSD"
    "DD_API_KEY"
    "DD_CLUSTER_AGENT_AUTH_TOKEN"
  ];
in
{
  meta = {
    version = release;
    description = "Datadog Agent on each node and Datadog Cluster Agent, managed by the Datadog Operator (DatadogAgent)";
    owner = "platform";
    defaultAliases = [ "datadogAgent" ];
    # Applications in every namespace send to the node agents on their own
    # node, so they find the one instance by name.
    scope = "cluster";
    # The node agents read Autodiscovery annotations on every pod.
    annotationDomains = [ "ad.datadoghq.com" ];
    # Upstream states no Kubernetes support range. Its end-to-end tests run
    # the Agent on Kubernetes 1.19 to 1.37. No version outside them is known
    # to fail. Move `supported` with `release`.
    k8s.supported = {
      minVersion = "1.19";
      maxVersion = "1.37";
      source = "the Kubernetes versions in the Datadog Agent's end-to-end tests (.gitlab/test/e2e/e2e_containers.yml)";
    };
  };

  deps.datadogOperator.assertions = dep: [
    {
      assertion = !(dep.out ? release) || lib.versions.majorMinor dep.out.release == operatorRelease;
      message = "deps.datadogOperator runs Datadog Operator ${dep.out.release}. This package builds a DatadogAgent resource for Datadog Operator ${operatorRelease}.";
      fix = "Point deps.datadogOperator at a matching Datadog Operator instance, or update kix/packages/experimental/datadog-agent for that operator version.";
    }
  ];

  assertions =
    { config, ... }:
    [
      {
        assertion = registryOf config.image == registryOf config.clusterAgent.image;
        message = "image.repository uses registry \"${registryOf config.image}\" while clusterAgent.image.repository uses \"${registryOf config.clusterAgent.image}\". The Datadog Operator sets a single registry path (global.registry) for both images.";
        fix = "Use the same registry path in both image.repository and clusterAgent.image.repository.";
        option = "clusterAgent.image";
      }
    ]
    ++
      map
        (message: {
          assertion = false;
          inherit message;
        })
        (
          kix.tolerations.problems {
            optionPath = "config.tolerations";
            inherit (config) tolerations;
          }
        );

  options = {
    image = kix.options.image {
      repository = "registry.datadoghq.com/agent";
      tag = release;
      digest = "sha256:209c46fefbac4d297df8aebeb35ffe81a45a98e83a19a822d6f78b583dace2be";
      description = "Container image for the Datadog Agent pods that run on each node.";
    };

    clusterAgent = {
      image = kix.options.image {
        repository = "registry.datadoghq.com/cluster-agent";
        tag = release;
        digest = "sha256:557fac3a4c785536f4b92789a8d3e3c6d542a28d3da2c1d9930134c46fb6fef9";
        tagText = "config.image.tag";
        description = "Container image for the Datadog Cluster Agent. `tag` defaults to `image.tag`, and `repository` must use the same registry path as `image.repository`.";
      };

      resources = kix.options.resources {
        requests = {
          cpu = "200m";
          memory = "256Mi";
        };
        limits = {
          cpu = "1";
          memory = "512Mi";
        };
        description = "Resource requests and limits for the `cluster-agent` container.";
      };
    };

    site = lib.mkOption {
      type = lib.types.enum sites;
      example = "datadoghq.eu";
      description = "Datadog site for your organization, matching the site of your API key.";
    };

    clusterName = lib.mkOption {
      type = lib.types.strMatching clusterNamePattern;
      example = "production";
      description = "Cluster name reported to Datadog. Use a unique name for each cluster in your Datadog organization. Must use lowercase letters, digits, dots, hyphens, and underscores, and each dot-separated part must start and end with a letter or digit.";
    };

    tags = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[^[:space:]]+");
      default = [ ];
      example = [
        "env:production"
        "team:platform"
      ];
      description = "Tags (such as `key:value`, with no spaces) added to all metrics, events, logs, and traces the agents send.";
    };

    logs.enabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Collect container logs from `/var/log/pods` on each node. By default, the agents collect logs only from containers with Datadog log annotations. Set `extraSpec.features.logCollection.containerCollectAll = true` to collect logs from all containers.";
    };

    apm.enabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Run the `trace-agent` container on each node, accept APM traces over the pod network on TCP port ${toString tracePort}, and expose `out.traceUrl`.";
    };

    dogstatsd.enabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Accept DogStatsD metrics over the pod network on UDP port ${toString dogstatsdPort}, and expose `out.dogstatsdHost` and `out.dogstatsdPort`.";
    };

    tolerations = lib.mkOption {
      type = lib.types.listOf kix.types.toleration;
      default = [ ];
      example = [
        {
          operator = "Exists";
          effect = "NoSchedule";
        }
      ];
      description = "Pod tolerations for the node agent DaemonSet, allowing it to run on tainted nodes such as control-plane nodes.";
    };

    resources = kix.options.resources {
      requests = {
        cpu = "200m";
        memory = "256Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
      description = "Resource requests and limits for the node agent's `agent` container.";
    };

    apm.resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "128Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
      description = "Resource requests and limits for the node agent's `trace-agent` container (used when `apm.enabled` is `true`).";
    };

    extraSpec = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        global.kubelet.tlsVerify = false;
        features.logCollection.containerCollectAll = true;
      };
      description = ''
        Extra fields deep-merged into the `DatadogAgent` (`v2alpha1`) `spec`.

        Kix rejects fields managed by package options, dependencies, or
        network policies:
        - `global`: `site`, `clusterName`, `tags`, `registry`, `credentials`,
          `clusterAgentToken`, `clusterAgentTokenSecret`, `networkPolicy`, and
          `localService.nameOverride` (because `out.dogstatsdHost` and
          `out.traceUrl` use the operator's default `<instance>-agent`
          Service).
        - `features`: `admissionController.enabled`, `logCollection.enabled`,
          `apm.enabled`, `apm.hostPortConfig`, `apm.unixDomainSocketConfig`,
          `dogstatsd.nonLocalTraffic`, `dogstatsd.hostPortConfig`,
          `dogstatsd.unixDomainSocketConfig`, and
          `clusterChecks.useClusterChecksRunners = true` (because this package
          creates no network policy for cluster check runner pods).
        - `override`: `image` and `hostNetwork` on `nodeAgent` and
          `clusterAgent`; `tolerations`, `priorityClassName`, and
          `containers.agent.env` on `nodeAgent`; `replicas` on `clusterAgent`;
          and ${lib.concatStringsSep ", " ownedEnv} in `nodeAgent.env` or
          `clusterAgent.env`.
      '';
    };
  };

  config =
    { config, ... }:
    {
      clusterAgent.image.tag = lib.mkDefault config.image.tag;
    };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        datadogOperator,
        apiKey,
        clusterAgentToken,
        priorityClass ? null,
        ...
      }:
      let
        operator =
          if datadogOperator.out ? operandSelectors then
            datadogOperator.out
          else
            scope.fail {
              dependency = "datadogOperator";
              message = "deps.datadogOperator does not expose out.operandSelectors. This package needs the DatadogAgent CRD and pod labels from a managed datadog-operator instance.";
              fix = "Point deps.datadogOperator at a packages.experimental.datadog-operator instance in the same namespace with deps.datadogOperator = ref.<namespace>.<instance>.";
            };
        operatorNamespace = (scope.forService datadogOperator).namespaceName;
        _sameNamespace =
          if operatorNamespace == ns then
            null
          else
            scope.fail {
              dependency = "datadogOperator";
              message = "deps.datadogOperator runs in namespace \"${operatorNamespace}\", which differs from this instance's namespace. The Datadog Operator watches only its own namespace.";
              fix = "Move this instance to namespace \"${operatorNamespace}\", or move the datadog-operator instance to namespace \"${ns}\".";
            };

        ak = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "apiKey";
          dep = apiKey;
          keys = [ "api-key" ];
        };
        token = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "clusterAgentToken";
          dep = clusterAgentToken;
          keys = [ "token" ];
        };
        # The agents read both secrets once at start, so a changed value
        # rolls their pods. A `secret-ref` has no content hash.
        checksumOf =
          key: binding:
          lib.optionalAttrs (binding.out ? contentHash && binding.out.contentHash != null) {
            "checksum/${key}" = binding.out.contentHash;
          };
        secretChecksums = checksumOf "api-key" ak // checksumOf "cluster-agent-token" token;

        # Refusals `kix.mergeGuarded` cannot word: each says what to do
        # instead.
        extra = config.extraSpec;
        envNames = component: map (e: e.name or null) (extra.override.${component}.env or [ ]);
        ownedEnvSet = builtins.filter (n: builtins.elem n ownedEnv) (
          envNames "nodeAgent" ++ envNames "clusterAgent"
        );
        _extraChecks =
          if extra ? global && extra.global ? localService && extra.global.localService ? nameOverride then
            scope.fail {
              option = "extraSpec";
              message = "extraSpec sets global.localService.nameOverride. out.dogstatsdHost, out.traceUrl, and generated caller network policies all target the operator's default Service \"${name}-agent\".";
              fix = "Remove global.localService.nameOverride from extraSpec. To change the \"<instance>-agent\" Service name prefix, rename this instance.";
            }
          else if (extra.features.clusterChecks.useClusterChecksRunners or false) == true then
            scope.fail {
              option = "extraSpec";
              message = "extraSpec sets features.clusterChecks.useClusterChecksRunners = true. This package creates no network policy for separate cluster check runner pods, which would block them from reaching Datadog or the Cluster Agent when network policies are enabled.";
              fix = "Remove features.clusterChecks.useClusterChecksRunners from extraSpec (or set it to false). By default, the node agents run the cluster checks dispatched by the Cluster Agent.";
            }
          else if ownedEnvSet != [ ] then
            scope.fail {
              option = "extraSpec";
              message = "extraSpec sets ${lib.concatStringsSep ", " ownedEnvSet} in override.nodeAgent.env or override.clusterAgent.env, overriding environment variables managed by this package.";
              fix = "Remove DD_USE_DOGSTATSD, DD_API_KEY, and DD_CLUSTER_AGENT_AUTH_TOKEN from extraSpec.override, and configure dogstatsd.enabled, deps.apiKey, or deps.clusterAgentToken instead.";
            }
          else
            null;

        agentSelector = operator.operandSelectors.agent name;
        clusterAgentSelector = operator.operandSelectors.clusterAgent name;

        clusterAgentReplicas = kix.availability.pick availability {
          none = 1;
          pod = 1;
          node = 2;
          zone = 2;
        };

        # Kix derives spread, a budget, and a rollout strategy only for
        # workloads it renders, so the Cluster Agent's override carries what
        # the derivation would give: the spread for the availability level, a
        # budget of one pod, and at `node` and `zone` a rollout that starts
        # no surge pod, which the hard spread would leave nowhere to run.
        clusterAgentPlacement = lib.optionalAttrs (clusterAgentReplicas > 1) (
          {
            topologySpreadConstraints = kix.availability.spreadConstraints {
              level = availability;
              selector = clusterAgentSelector;
              topology = clusterConfig.cluster.topology;
              kind = "Deployment";
            };
            createPodDisruptionBudget = true;
          }
          // lib.optionalAttrs (kix.availability.atLeast "node" availability) {
            updateStrategy = {
              type = "RollingUpdate";
              rollingUpdate = {
                maxSurge = 0;
                maxUnavailable = 1;
              };
            };
          }
        );

        receiverPorts =
          lib.optional config.dogstatsd.enabled {
            port = dogstatsdPort;
            protocol = "UDP";
          }
          ++ lib.optional config.apm.enabled (tcp tracePort);

        baseSpec = {
          global = {
            inherit (config) site clusterName;
            registry = registryOf config.image;
            credentials.apiSecret = {
              secretName = ak.out.name;
              keyName = "api-key";
            };
            clusterAgentTokenSecret = {
              secretName = token.out.name;
              keyName = "token";
            };
            # Kix writes the network policy.
            networkPolicy.create = false;
          }
          // lib.optionalAttrs (config.tags != [ ]) { inherit (config) tags; };
          features = {
            admissionController.enabled = false;
            remoteConfiguration.enabled = false;
            orchestratorExplorer.enabled = false;
            externalMetricsServer.enabled = false;
            serviceDiscovery.enabled = false;
            clusterChecks.enabled = true;
            logCollection.enabled = config.logs.enabled;
            apm = {
              inherit (config.apm) enabled;
              hostPortConfig.enabled = false;
              unixDomainSocketConfig.enabled = false;
            };
            dogstatsd = {
              nonLocalTraffic = config.dogstatsd.enabled;
              hostPortConfig.enabled = false;
              unixDomainSocketConfig.enabled = false;
            };
          };
          override = {
            nodeAgent = {
              image = imageSpec config.image;
              annotations = secretChecksums;
              hostNetwork = false;
              tolerations = kix.tolerations.render config.tolerations;
              containers = {
                agent = {
                  inherit (config) resources;
                }
                # The core agent runs DogStatsD whatever the operator's
                # spec says, so the package turns it off here.
                // lib.optionalAttrs (!config.dogstatsd.enabled) {
                  env = [
                    {
                      name = "DD_USE_DOGSTATSD";
                      value = "false";
                    }
                  ];
                };
              }
              // lib.optionalAttrs config.apm.enabled {
                trace-agent.resources = config.apm.resources;
              };
            }
            // lib.optionalAttrs (priorityClass != null) {
              priorityClassName = priorityClass.out.name;
            };
            clusterAgent = {
              image = imageSpec config.clusterAgent.image;
              annotations = secretChecksums;
              hostNetwork = false;
              replicas = clusterAgentReplicas;
              containers.cluster-agent.resources = config.clusterAgent.resources;
            }
            // clusterAgentPlacement;
          };
        };

        spec = kix.mergeGuarded {
          inherit scope locked;
        } baseSpec config.extraSpec;

        # The Cluster Agent's final placement and rollout after extraSpec,
        # checked as Kix checks the Deployments it renders.
        clusterAgentOverride = spec.override.clusterAgent or { };
        placementProblems = kix.availability.operandProblems {
          level = availability;
          what = "The Cluster Agent Deployment of DatadogAgent `${name}`";
          option = "extraSpec.override.clusterAgent";
          replicas = clusterAgentOverride.replicas or 1;
          podSpec = lib.filterAttrs (
            n: _:
            builtins.elem n [
              "topologySpreadConstraints"
              "affinity"
            ]
          ) clusterAgentOverride;
          podLabels = clusterAgentSelector;
          namespace = ns;
          topology = clusterConfig.cluster.topology;
          zones = clusterConfig.cluster.capabilities.availabilityZones or null;
          strategy = clusterAgentOverride.updateStrategy or { };
        };

        netpol = scope.networkPolicyEnforcer.netpol;
        intentEgress =
          intents: (netpol.translateIntentRules { intents.datadog.egress = intents; }).egressRules;
        toIntake = {
          to = "world";
          ports = [ (tcp intakePort) ];
        };
        # The node agents call the Cluster Agent's API and read its
        # metrics; a follower calls the leader's API.
        agentPorts = map tcp [
          clusterAgentPort
          clusterAgentMetricsPort
        ];
        peerPorts = [ (tcp clusterAgentPort) ];
        toClusterAgent =
          ports:
          netpol.mkServiceEgressRule {
            selector = clusterAgentSelector;
            namespace = ns;
            sourceNamespace = ns;
            inherit ports;
          };
        fromAgents =
          selector: ports:
          netpol.mkCallerIngressRule {
            callerSelector = selector;
            callerNamespace = ns;
            inherit ports;
          };
      in
      builtins.seq _sameNamespace (
        builtins.seq _extraChecks {
          agent =
            if placementProblems != [ ] then
              scope.fail placementProblems
            else
              scope.mkCR operator.crds.DatadogAgent {
                inherit name spec;
              };

          # The operator's local Service for the receivers. Kix derives a
          # caller's egress, and the node agents' ingress, from a reference
          # to it.
          localService =
            if receiverPorts != [ ] then
              scope.mkServiceRef {
                name = "${name}-agent";
                selector = agentSelector;
                ports = receiverPorts;
                requires = [ self.agent ];
              }
            else
              null;

          agentEgress = kix.operandPolicy {
            inherit scope;
            name = "${name}-agent-egress";
            operandOf = self.agent;
            selector = agentSelector;
            egress = [
              netpol.dnsEgressRule
              netpol.apiServerEgressRule
              (toClusterAgent agentPorts)
            ]
            ++ intentEgress [
              toIntake
              # The Agent's ntp check asks public NTP servers for the node's
              # clock offset.
              {
                to = "world";
                ports = [
                  {
                    port = ntpPort;
                    protocol = "UDP";
                  }
                ];
              }
              # The node agents read their own node's kubelet, which runs on
              # the host network.
              {
                to = "world";
                entities = [ "host" ];
                ports = [ (tcp kubeletPort) ];
              }
            ];
          };

          clusterAgentEgress = kix.operandPolicy {
            inherit scope;
            name = "${name}-cluster-agent-egress";
            operandOf = self.agent;
            selector = clusterAgentSelector;
            egress = [
              netpol.dnsEgressRule
              netpol.apiServerEgressRule
            ]
            # A follower forwards the node agents' requests to the leader.
            ++ lib.optional (clusterAgentReplicas > 1) (toClusterAgent peerPorts)
            ++ intentEgress [ toIntake ];
          };

          clusterAgentIngress = kix.operandPolicy {
            inherit scope;
            name = "${name}-cluster-agent-ingress";
            operandOf = self.agent;
            selector = clusterAgentSelector;
            ingress = [
              (fromAgents agentSelector agentPorts)
            ]
            ++ lib.optional (clusterAgentReplicas > 1) (fromAgents clusterAgentSelector peerPorts);
          };

          # The operator creates the node agents' DaemonSet from the
          # DatadogAgent resource, so Kix never renders their pods.
          nodeAgentPods = scope.createdPods {
            needs = {
              runAsRoot = "Datadog node agents run as root to read root-owned pod log files and the node's /proc.";
              hostPath = {
                "/proc" = "The agent reads host process and network statistics from /proc.";
                "/sys/fs/cgroup" = "The agent reads each container's CPU and memory use from /sys/fs/cgroup.";
                "/var/log/pods" = "The agent tails pod log files under /var/log/pods.";
                "/var/run" =
                  "The agent connects to the /var/run container runtime socket for container metadata, and socket access is equivalent to root on the node.";
              };
            };
          };

          root = {
            resource = self.agent;
            requires = builtins.filter (r: r != null) [
              self.agentEgress
              self.clusterAgentEgress
              self.clusterAgentIngress
            ];
            out = {
              version = kix.image.version config.image;
              dogstatsdHost = if config.dogstatsd.enabled then self.localService.out.fqdn else null;
              dogstatsdPort = if config.dogstatsd.enabled then dogstatsdPort else null;
              # A Service reference publishes no `url` builder.
              traceUrl =
                if config.apm.enabled then "http://${self.localService.out.fqdn}:${toString tracePort}" else null;
              extraImages = [
                (kix.image.ref config.image)
                (kix.image.ref config.clusterAgent.image)
              ];
            };
          };
        }
      )
    )
  ];
}
