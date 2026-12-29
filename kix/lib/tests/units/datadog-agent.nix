# Tests for kix/packages/experimental/datadog-operator and
# kix/packages/experimental/datadog-agent: the operator's flags and
# variables, its release check and one-per-cluster refusal, the
# DatadogAgent spec each datadog-agent option writes, the Cluster Agent's
# placement, the paths extraSpec
# may not set, the option checks, the operator namespace and release
# checks, the registry check, the network policies for the operator's
# pods, and two DatadogAgents beside one operator. Everything runs in
# namespace `dd` with a `secret` API key.

{
  lib,
  publicKix,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  netpolOn,
  ...
}:

let
  operatorPackage = import ../../../packages/experimental/datadog-operator;
  agentPackage = import ../../../packages/experimental/datadog-agent;
  secretPackage = import ../../../packages/stable/secret;
  priorityClassPackage = import ../../../packages/stable/priority-class;

  # An operator in `operatorNs` and DatadogAgent `name` in `ns`.
  install =
    {
      ns ? "dd",
      operatorNs ? ns,
      name ? "datadog",
      config ? { },
      operator ? { },
      priorityClass ? false,
    }:
    { ref, ... }:
    let
      agentInstances = {
        ${name} = {
          package = agentPackage;
          deps.datadogOperator = ref.${operatorNs}.datadog-operator;
          approve.createdPods.hostPath = [
            "/proc"
            "/sys/fs/cgroup"
            "/var/log/pods"
            "/var/run"
          ];
          config = {
            site = "datadoghq.eu";
            clusterName = "unit";
          }
          // config;
        }
        // lib.optionalAttrs priorityClass {
          deps.priorityClass = ref.${ns}."${name}-priority";
        };
        "${name}-api-key" = {
          package = secretPackage;
          aliases = [ "apiKey" ];
          config.stringData.api-key = "key";
        };
        "${name}-token" = {
          package = secretPackage;
          aliases = [ "clusterAgentToken" ];
          config.stringData.token = "0123456789abcdef0123456789abcdef";
        };
      }
      // lib.optionalAttrs priorityClass {
        "${name}-priority" = {
          package = priorityClassPackage;
          config.value = 1000;
        };
      };
    in
    {
      instances = lib.recursiveUpdate {
        ${operatorNs}.datadog-operator = {
          package = operatorPackage;
          config = operator;
        };
      } { ${ns} = agentInstances; };
    };

  clusterWith =
    {
      availability ? null,
      netpol ? false,
      ...
    }@args:
    mkCluster (
      [
        (install (
          removeAttrs args [
            "availability"
            "netpol"
          ]
        ))
      ]
      ++ lib.optional (availability != null) {
        cluster.capabilities.multiNode = true;
        instances.dd.datadog.availability = availability;
      }
      ++ lib.optional netpol netpolOn
    );

  ddaOf = c: byName "datadog" (ofKind "DatadogAgent" (manifests c));
  specOf = c: (ddaOf c).spec;
  operatorOf = c: byName "datadog-operator" (ofKind "Deployment" (manifests c));
  operatorContainer = c: builtins.head (operatorOf c).spec.template.spec.containers;
  operatorEnv =
    c:
    builtins.listToAttrs (
      map (e: {
        inherit (e) name;
        value = e.value or e.valueFrom;
      }) (operatorContainer c).env
    );
  policy = c: n: byName n (ofKind "CiliumNetworkPolicy" (manifests c));
  outOf = c: c.instances.dd.datadog.out;

  # The package's dependency assertions, called directly, so a test reads
  # the release check alone.
  releaseAccepted =
    release:
    builtins.all (a: a.assertion) (
      (agentPackage {
        scope = { };
        lib = lib;
        kix = { };
        availability = null;
      }).deps.datadogOperator.assertions
        { out.release = release; }
    );
in
{
  # The operator watches its own namespace, sends nothing to Datadog, and
  # applies both definitions and the vendored roles.
  datadog-agent-operator-defaults =
    let
      c = clusterWith { };
      e = operatorEnv c;
      args = (operatorContainer c).args;
      ms = manifests c;
    in
    (
      e.WATCH_NAMESPACE.fieldRef.fieldPath == "metadata.namespace"
      && builtins.elem "-operatorMetricsEnabled=false" args
      && builtins.elem "-remoteConfigEnabled=false" args
      && byName "datadogagents.datadoghq.com" (ofKind "CustomResourceDefinition" ms) != null
      && byName "datadogagentinternals.datadoghq.com" (ofKind "CustomResourceDefinition" ms) != null
      && byName "datadog-operator" (ofKind "ClusterRole" ms) != null
      && byName "datadog-operator-leader-election" (ofKind "Role" ms) != null
    )
    || throw "datadog-operator defaults: args ${builtins.toJSON args}";

  # The flags and variables the package sets are refused; others pass.
  datadog-agent-operator-owned-refused =
    let
      refused = builtins.filter (x: x) [
        (evalFails (clusterWith {
          operator.extraArgs = [ "-operatorMetricsEnabled=true" ];
        }))
        (evalFails (clusterWith {
          operator.extraArgs = [ "--remoteConfigEnabled=true" ];
        }))
        (evalFails (clusterWith {
          operator.env.WATCH_NAMESPACE = "";
        }))
        (evalFails (clusterWith {
          operator.env.DD_API_KEY = "x";
        }))
      ];
      c = clusterWith {
        operator = {
          extraArgs = [ "-loglevel=debug" ];
          env.DD_LOG_LEVEL = "debug";
        };
      };
    in
    (
      builtins.length refused == 4
      && builtins.elem "-loglevel=debug" (operatorContainer c).args
      && (operatorEnv c).DD_LOG_LEVEL == "debug"
    )
    || throw "datadog-operator: ${toString (builtins.length refused)} of 4 owned settings refused";

  # An image of another minor release fails; the package's own passes.
  datadog-agent-operator-release-checked =
    (
      evalFails (clusterWith {
        operator.image.tag = "1.31.0";
      })
      && !(evalFails (clusterWith { }))
    )
    || throw "datadog-operator: an image of another release was accepted";

  # A second operator in the cluster is refused.
  datadog-agent-operator-one-per-cluster =
    evalFails (mkCluster [
      (install { })
      { instances.other.datadog-operator.package = operatorPackage; }
    ])
    || throw "datadog-operator: two operators in one cluster were accepted";

  # The defaults: admission controller, remote configuration, and the
  # receivers off, the API key from the secret, images pinned by digest,
  # and no local Service.
  datadog-agent-defaults =
    let
      c = clusterWith { };
      s = specOf c;
      out = outOf c;
    in
    (
      s.features.admissionController.enabled == false
      && s.features.remoteConfiguration.enabled == false
      && s.features.apm.enabled == false
      && s.features.dogstatsd.nonLocalTraffic == false
      && s.features.logCollection.enabled == false
      &&
        s.global.credentials.apiSecret == {
          secretName = "datadog-api-key";
          keyName = "api-key";
        }
      && s.global.registry == "registry.datadoghq.com"
      && s.override.nodeAgent.image.name == "agent"
      && lib.hasPrefix "7.87.0@sha256:" s.override.nodeAgent.image.tag
      && s.override.clusterAgent.image.name == "cluster-agent"
      &&
        s.override.nodeAgent.containers.agent.env == [
          {
            name = "DD_USE_DOGSTATSD";
            value = "false";
          }
        ]
      &&
        s.global.clusterAgentTokenSecret == {
          secretName = "datadog-token";
          keyName = "token";
        }
      &&
        builtins.attrNames s.override.nodeAgent.annotations == [
          "checksum/api-key"
          "checksum/cluster-agent-token"
        ]
      && s.override.clusterAgent.annotations == s.override.nodeAgent.annotations
      && builtins.length out.extraImages == 2
      && !(s.override.nodeAgent ? priorityClassName)
      && !(s.global ? tags)
      && ofKind "Service" (manifests c) == [ ]
      && out.traceUrl == null
      && out.dogstatsdHost == null
      && out.version == "7.87.0"
    )
    || throw "datadog-agent defaults: spec ${builtins.toJSON s}";

  # At `node` the two Cluster Agent replicas spread hard over nodes,
  # counting only pods of their own revision, get a budget, and roll out
  # without a surge pod. One replica at `none` gets none of it.
  datadog-agent-cluster-agent-placement =
    let
      at =
        availability:
        (specOf (clusterWith {
          inherit availability;
        })).override.clusterAgent;
      node = at "node";
      none = at "none";
      hostSpread = builtins.filter (
        c: c.topologyKey == "kubernetes.io/hostname"
      ) node.topologySpreadConstraints;
    in
    (
      node.replicas == 2
      && builtins.length hostSpread == 1
      && (builtins.head hostSpread).whenUnsatisfiable == "DoNotSchedule"
      && !((builtins.head hostSpread) ? matchLabelKeys)
      && node.createPodDisruptionBudget
      &&
        node.updateStrategy.rollingUpdate == {
          maxSurge = 0;
          maxUnavailable = 1;
        }
      && none.replicas == 1
      && !(none ? topologySpreadConstraints)
      && !(none ? createPodDisruptionBudget)
      && !(none ? updateStrategy)
      # An override that empties the spread ([K3077]) or a rollout that
      # starts surge pods ([K1335]) is refused at `node`.
      && evalFails (clusterWith {
        availability = "node";
        config.extraSpec.override.clusterAgent.topologySpreadConstraints = [ ];
      })
      && evalFails (clusterWith {
        availability = "node";
        config.extraSpec.override.clusterAgent.updateStrategy.rollingUpdate.maxSurge = 1;
      })
      && !evalFails (clusterWith {
        availability = "pod";
        config.extraSpec.override.clusterAgent.updateStrategy.rollingUpdate.maxSurge = 1;
      })
    )
    || throw "datadog-agent cluster agent placement: ${builtins.toJSON { inherit node none; }}";

  # Each toggle writes its feature and outputs, and the receivers get the
  # operator's local Service.
  datadog-agent-toggles =
    let
      c = clusterWith {
        config = {
          logs.enabled = true;
          apm.enabled = true;
          dogstatsd.enabled = true;
          tags = [ "env:test" ];
        };
        priorityClass = true;
      };
      s = specOf c;
      out = outOf c;
    in
    (
      s.features.apm.enabled
      && s.features.dogstatsd.nonLocalTraffic
      && s.features.logCollection.enabled
      && s.global.tags == [ "env:test" ]
      && s.override.nodeAgent.containers ? trace-agent
      && !(s.override.nodeAgent.containers.agent ? env)
      && s.override.nodeAgent.priorityClassName == "datadog-priority"
      && out.traceUrl == "http://datadog-agent.dd.svc.cluster.local:8126"
      && out.dogstatsdHost == "datadog-agent.dd.svc.cluster.local"
      && out.dogstatsdPort == 8125
    )
    || throw "datadog-agent toggles: spec ${builtins.toJSON s}";

  # extraSpec may not set a path the package writes; other paths merge.
  datadog-agent-extra-spec-locked =
    let
      refusedPaths = [
        [
          "global"
          "site"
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
          "hostPortConfig"
        ]
        [
          "features"
          "dogstatsd"
          "unixDomainSocketConfig"
        ]
        [
          "override"
          "nodeAgent"
          "image"
        ]
        [
          "override"
          "clusterAgent"
          "replicas"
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
      accepted = builtins.filter (
        path:
        !(evalFails (clusterWith {
          config.extraSpec = lib.setAttrByPath path { x = 1; };
        }))
      ) refusedPaths;
      merged = specOf (clusterWith {
        config.extraSpec = {
          global.kubelet.tlsVerify = false;
          features.logCollection.containerCollectAll = true;
        };
      });
    in
    (
      accepted == [ ]
      && merged.global.kubelet.tlsVerify == false
      && merged.features.logCollection.containerCollectAll
      && merged.features.logCollection.enabled == false
    )
    || throw "datadog-agent extraSpec accepted ${builtins.toJSON accepted}";

  # The extraSpec settings refused with their own message, beside a value
  # of each that passes.
  datadog-agent-extra-spec-refusals =
    let
      envOf = component: vars: {
        config.extraSpec.override.${component}.env = map (n: {
          name = n;
          value = "x";
        }) vars;
      };
    in
    (
      evalFails (clusterWith {
        config.extraSpec.global.localService.nameOverride = "other";
      })
      && evalFails (clusterWith {
        config.extraSpec.features.clusterChecks.useClusterChecksRunners = true;
      })
      && evalFails (clusterWith (envOf "nodeAgent" [ "DD_USE_DOGSTATSD" ]))
      && evalFails (clusterWith (envOf "clusterAgent" [ "DD_API_KEY" ]))
      && !(evalFails (clusterWith {
        config.extraSpec.global.localService.forceEnableLocalService = true;
      }))
      # A null block sets no Service name.
      && !(evalFails (clusterWith {
        config.extraSpec.global.localService = null;
      }))
      && !(evalFails (clusterWith {
        config.extraSpec.features.clusterChecks.useClusterChecksRunners = false;
      }))
      && !(evalFails (clusterWith (envOf "nodeAgent" [ "DD_LOG_LEVEL" ])))
    )
    || throw "datadog-agent: an extraSpec refusal failed, or its control was refused";

  # site is an enum, clusterName follows upstream's pattern, and a tag has
  # no spaces.
  datadog-agent-option-checks =
    (
      evalFails (clusterWith {
        config.site = "datadoghq.example";
      })
      && evalFails (clusterWith {
        config.clusterName = "Has-Capitals";
      })
      && evalFails (clusterWith {
        config.clusterName = "-leading";
      })
      && evalFails (clusterWith {
        config.tags = [ "two words" ];
      })
      && !(evalFails (clusterWith {
        config.clusterName = "eu.prod_1";
      }))
    )
    || throw "datadog-agent: site, clusterName, or tags accepted a bad value";

  # A toleration Kubernetes would reject fails evaluation.
  datadog-agent-toleration-checked =
    (
      evalFails (clusterWith {
        config.tolerations = [
          {
            operator = "Exists";
            value = "x";
          }
        ];
      })
      && !(evalFails (clusterWith {
        config.tolerations = [ { operator = "Exists"; } ];
      }))
    )
    || throw "datadog-agent: tolerations were not checked";

  # The two images must share a registry.
  datadog-agent-one-registry =
    (
      evalFails (clusterWith {
        config.clusterAgent.image.repository = "gcr.io/datadoghq/cluster-agent";
      })
      && !(evalFails (clusterWith {
        config = {
          image.repository = "gcr.io/datadoghq/agent";
          clusterAgent.image.repository = "gcr.io/datadoghq/cluster-agent";
        };
      }))
    )
    || throw "datadog-agent: images from two registries were accepted";

  # The DatadogAgent must sit in the operator's namespace.
  datadog-agent-operator-namespace =
    evalFails (clusterWith {
      operatorNs = "elsewhere";
    })
    || throw "datadog-agent: a DatadogAgent outside the operator's namespace was accepted";

  # The DatadogAgent fields are those of operator 1.33.
  datadog-agent-operator-release =
    (releaseAccepted "1.33.0" && releaseAccepted "1.33.4" && !(releaseAccepted "1.32.4"))
    || throw "datadog-agent: the operator release check is wrong";

  # Under an enforcer: what each operand policy allows, and the Cluster
  # Agents' peer rules from `node` up.
  datadog-agent-network-policy =
    let
      single = clusterWith {
        availability = "none";
        netpol = true;
      };
      ha = clusterWith {
        availability = "node";
        netpol = true;
      };
      rulesOf =
        c: n: dir:
        (policy c n).spec.${dir};
      kinds = map (r: r.stubRule);
      intents =
        rules:
        map (r: removeAttrs r [ "stubRule" ]) (builtins.filter (r: r.stubRule == "intent-egress") rules);
      portsOf = rules: map (r: r.ports) (builtins.filter (r: r ? ports) rules);
      agentEgress = rulesOf single "datadog-agent-egress" "egress";
      tcp = port: {
        inherit port;
        protocol = "TCP";
      };
    in
    (
      kinds agentEgress == [
        "dns-egress"
        "apiserver-egress"
        "service-egress"
        "intent-egress"
        "intent-egress"
        "intent-egress"
      ]
      &&
        intents agentEgress == [
          {
            to = "world";
            ports = [ (tcp 443) ];
          }
          {
            to = "world";
            ports = [
              {
                port = 123;
                protocol = "UDP";
              }
            ];
          }
          {
            to = "world";
            entities = [ "host" ];
            ports = [ (tcp 10250) ];
          }
        ]
      &&
        (builtins.elemAt agentEgress 2).ports == [
          (tcp 5005)
          (tcp 5000)
        ]
      &&
        kinds (rulesOf single "datadog-cluster-agent-egress" "egress") == [
          "dns-egress"
          "apiserver-egress"
          "intent-egress"
        ]
      &&
        kinds (rulesOf ha "datadog-cluster-agent-egress" "egress") == [
          "dns-egress"
          "apiserver-egress"
          "service-egress"
          "intent-egress"
        ]
      &&
        portsOf (rulesOf single "datadog-cluster-agent-ingress" "ingress") == [
          [
            (tcp 5005)
            (tcp 5000)
          ]
        ]
      &&
        portsOf (rulesOf ha "datadog-cluster-agent-ingress" "ingress") == [
          [
            (tcp 5005)
            (tcp 5000)
          ]
          [ (tcp 5005) ]
        ]
      && (specOf single).override.clusterAgent.replicas == 1
      && (specOf ha).override.clusterAgent.replicas == 2
    )
    || throw "datadog-agent network policy: agent egress ${builtins.toJSON agentEgress}";

  # On GKE, Kix writes standard NetworkPolicy. The kubelet rule needs the
  # node ranges, and with them the agents' policy names the kubelet, NTP,
  # intake, and Cluster Agent ports.
  datadog-agent-network-policy-standard =
    let
      gke =
        modules:
        publicKix.buildCluster {
          name = "test";
          modules = [
            publicKix.flavors.gke
            {
              networkPolicy.enable = true;
              cluster.network.apiServer.cidrs = [ "10.1.0.1/32" ];
            }
            (install { })
          ]
          ++ modules;
        };
      withNodes = gke [ { cluster.network.nodeCidrs = [ "10.0.0.0/16" ]; } ];
      agentPolicy = byName "datadog-agent-egress" (ofKind "NetworkPolicy" (manifests withNodes));
      ports = lib.concatMap (
        r: map (p: "${toString p.port}/${p.protocol}") (r.ports or [ ])
      ) agentPolicy.spec.egress;
    in
    (
      evalFails (gke [ ])
      && builtins.elem "10250/TCP" ports
      && builtins.elem "123/UDP" ports
      && builtins.elem "443/TCP" ports
      && builtins.elem "5005/TCP" ports
    )
    || throw "datadog-agent standard policy: ports ${builtins.toJSON ports}";

  # The node agents read every pod's ad.datadoghq.com annotations, so a
  # second DatadogAgent in the cluster is refused; one evaluates.
  datadog-agent-one-per-cluster =
    let
      second =
        { ref, ... }:
        {
          instances.dd.second = {
            package = agentPackage;
            deps = {
              datadogOperator = ref.dd.datadog-operator;
              apiKey = ref.dd.datadog-api-key;
              clusterAgentToken = ref.dd.datadog-token;
            };
            approve.createdPods.hostPath = [
              "/proc"
              "/sys/fs/cgroup"
              "/var/log/pods"
              "/var/run"
            ];
            config = {
              site = "datadoghq.com";
              clusterName = "unit";
            };
          };
        };
    in
    (
      evalFails (mkCluster [
        (install { })
        second
      ])
      && !(evalFails (mkCluster [ (install { }) ]))
    )
    || throw "datadog-agent: a second DatadogAgent was accepted";
}
