# Tests for the controls Kix reads from rendered pods (`podSecurity.needs`)
# and for the `needs` reasons a package gives on a workload builder.

{
  lib,
  mkCluster,
  baseInstances,
  evalFails,
  manifests,
  ...
}:

let
  podSecurity = import ../../eval/pod-security.nix { inherit lib; };

  # Return `[ "<control>=<value>" ]` for the needs of a DaemonSet whose pod
  # template is `template`.
  needsOf =
    template:
    map (n: "${n.where}: ${n.control}=${builtins.toJSON n.value}") (
      podSecurity.needs {
        apiVersion = "apps/v1";
        kind = "DaemonSet";
        spec.template = template;
      }
    );

  nonRoot = {
    runAsNonRoot = true;
  };

  # A package with one DaemonSet whose pod spec is `podSpec` and whose builder
  # call adds `extra`.
  agentPackage = podSpec: extra: {
    build =
      { self, scope, ... }:
      {
        agent = scope.mkDaemonSet (
          {
            name = "agent";
            spec = {
              selector.matchLabels = scope.selectorLabels;
              template = {
                metadata.labels = scope.selectorLabels;
                spec = podSpec;
              };
            };
          }
          // extra
        );
        root = self.agent;
      };
  };

  logAgentSpec = {
    securityContext = nonRoot;
    volumes = [
      {
        name = "logs";
        hostPath.path = "/var/log";
      }
    ];
    containers = [
      {
        name = "agent";
        image = "registry.example.com/agent:1";
        securityContext.capabilities.add = [ "DAC_READ_SEARCH" ];
        volumeMounts = [
          {
            name = "logs";
            mountPath = "/var/log";
            readOnly = true;
          }
        ];
      }
    ];
  };

  # What `logAgentSpec` uses beyond the baseline floor.
  logAgentApproval = {
    hostPath = [ "/var/log" ];
    capabilities = [ "DAC_READ_SEARCH" ];
  };

  clusterWithApproval =
    approve: package:
    mkCluster [
      baseInstances
      {
        instances.logging.agent = {
          inherit package approve;
        };
      }
    ];

  clusterWith = clusterWithApproval logAgentApproval;

  buildsWith =
    approve: package: builtins.deepSeq (manifests (clusterWithApproval approve package)) true;

  builds = buildsWith logAgentApproval;

  # A Helm chart that renders `logAgentSpec` as DaemonSet `chart-agent`.
  stubHelm = import ../../helm.nix {
    inherit lib;
    readRender = _: [
      {
        apiVersion = "apps/v1";
        kind = "DaemonSet";
        metadata.name = "chart-agent";
        spec = {
          selector.matchLabels.app = "chart-agent";
          template = {
            metadata.labels.app = "chart-agent";
            spec = logAgentSpec;
          };
        };
      }
    ];
  };

  chartPackage = needs: {
    build =
      { scope, ... }:
      let
        resources = stubHelm.importChart {
          inherit scope needs;
          chart = "/nix/store/00000000000000000000000000000000-chart";
          releaseName = "stub";
        };
      in
      resources.mkParts { root = resources.get "DaemonSet" "chart-agent"; };
  };
  refused = package: evalFails (clusterWith package);
in
{
  pod-needs-reads-controls =
    let
      found = needsOf {
        metadata.annotations."container.apparmor.security.beta.kubernetes.io/a" = "unconfined";
        spec = {
          hostNetwork = true;
          volumes = [
            {
              name = "logs";
              hostPath.path = "/var/log";
            }
            {
              name = "state";
              hostPath.path = "/var/lib/agent";
            }
            {
              name = "share";
              nfs.server = "nfs.example.com";
            }
            {
              name = "data";
              persistentVolumeClaim.claimName = "data";
            }
          ];
          containers = [
            {
              name = "a";
              securityContext = {
                runAsUser = 0;
                allowPrivilegeEscalation = true;
                capabilities.add = [
                  "BPF"
                  "CHOWN"
                ];
              };
              ports = [
                {
                  containerPort = 53;
                  hostPort = 53;
                }
                { containerPort = 8080; }
              ];
              volumeMounts = [
                {
                  name = "logs";
                  mountPath = "/var/log";
                  readOnly = true;
                }
                {
                  name = "state";
                  mountPath = "/state";
                }
              ];
            }
          ];
          initContainers = [
            {
              name = "init";
              securityContext = {
                runAsNonRoot = true;
                privileged = true;
                seccompProfile.type = "Unconfined";
                procMount = "Unmasked";
              };
            }
          ];
        };
      };
      expected = [
        "pod: hostNetwork=true"
        "pod: hostPath={\"path\":\"/var/log\",\"readOnly\":true}"
        "pod: hostPath={\"path\":\"/var/lib/agent\",\"readOnly\":false}"
        "pod: volumeTypes=\"nfs\""
        "container 'a': allowPrivilegeEscalation=true"
        "container 'a': runAsRoot=true"
        "container 'a': appArmorProfile=\"Unconfined\""
        "container 'a': capabilities=\"BPF\""
        "container 'a': capabilities=\"CHOWN\""
        "container 'a': hostPorts=53"
        "init container 'init': privileged=true"
        "init container 'init': seccompProfile=\"Unconfined\""
        "init container 'init': procMount=\"Unmasked\""
      ];
    in
    found == expected || throw "needs read wrongly: ${builtins.toJSON found}";

  # A container is root unless a user id or runAsNonRoot says otherwise. The
  # container's own setting wins over the pod's.
  pod-needs-run-as-root =
    let
      rootIn =
        spec:
        builtins.any (lib.hasSuffix "runAsRoot=true") (needsOf {
          inherit spec;
        });
      with' = podContext: containerContext: {
        securityContext = podContext;
        containers = [
          {
            name = "c";
            securityContext = containerContext;
          }
        ];
      };
    in
    (
      rootIn (with' { } { })
      && !(rootIn (with' nonRoot { }))
      && !(rootIn (with' { runAsUser = 1000; } { }))
      && rootIn (with' nonRoot { runAsUser = 0; })
      && rootIn (with' { runAsUser = 1000; } { runAsUser = 0; })
      && !(rootIn (with' { } { runAsNonRoot = true; }))
    )
    || throw "runAsRoot is read wrongly";

  # A pod that uses no control needs nothing, and a manifest that creates no
  # pods has no needs.
  pod-needs-none =
    (
      needsOf {
        spec = {
          securityContext = nonRoot;
          containers = [ { name = "c"; } ];
        };
      } == [ ]
      &&
        podSecurity.needs {
          apiVersion = "v1";
          kind = "ConfigMap";
          data.a = "b";
        } == [ ]
    )
    || throw "a pod with no controls, or a ConfigMap, has needs";

  pod-needs-reasons-accepted =
    let
      cluster = clusterWith (
        agentPackage logAgentSpec {
          needs = {
            hostPath = "reads pod logs under /var/log";
            capabilities.DAC_READ_SEARCH = "reads log files the kubelet writes with mode 0640";
          };
        }
      );
      agent = cluster.instances.logging.agent.raw.agent;
    in
    (
      builtins.deepSeq (manifests cluster) true
      && agent._build.needs.hostPath == "reads pod logs under /var/log"
      && !(agent.rawManifest ? needs)
    )
    || throw "reasons were refused, not kept, or reached the manifest";

  pod-needs-reasons-refused =
    (
      # A control Kix does not read.
      refused (agentPackage logAgentSpec { needs.hostFiles = "reads logs"; })
      # A control the pods do not use.
      && refused (agentPackage logAgentSpec { needs.privileged = "programs the kernel"; })
      # A capability the pods do not add.
      && refused (agentPackage logAgentSpec { needs.capabilities.SYS_ADMIN = "mounts filesystems"; })
      # A reason for image volumes, which need no approval at any level.
      &&
        builtins.all
          (
            volumeTypes:
            refused (
              agentPackage (
                logAgentSpec
                // {
                  volumes = logAgentSpec.volumes ++ [
                    {
                      name = "model";
                      image.reference = "registry.example.com/model:1";
                    }
                  ];
                }
              ) { needs = { inherit volumeTypes; }; }
            )
          )
          [
            { image = "reads the model"; }
            "reads the model"
          ]
      # An empty reason.
      && refused (agentPackage logAgentSpec { needs.hostPath = ""; })
      # The same package with a correct reason builds.
      && builds (agentPackage logAgentSpec { needs.hostPath = "reads pod logs under /var/log"; })
    )
    || throw "a wrong `needs` was accepted, or a correct one refused";

  pod-needs-only-on-pod-kinds =
    let
      configMap = needs: {
        build =
          { self, scope, ... }:
          {
            config = scope.mkResource (
              {
                apiVersion = "v1";
                kind = "ConfigMap";
                name = "config";
                data.a = "b";
              }
              // needs
            );
            root = self.config;
          };
      };
    in
    (
      refused (configMap {
        needs.hostPath = "reads logs";
      })
      && buildsWith { } (configMap { })
    )
    || throw "`needs` on a ConfigMap was accepted, or the ConfigMap failed without it";

  # The instance collects the controls of each workload with their reasons,
  # and the controls of pods it creates at runtime.
  pod-needs-collected-per-instance =
    let
      package = {
        build =
          { self, scope, ... }:
          {
            agent = scope.mkDaemonSet {
              name = "agent";
              needs.hostPath = "reads pod logs under /var/log";
              spec = {
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = scope.selectorLabels;
                  spec = logAgentSpec;
                };
              };
            };
            proxies = scope.createdPods {
              needs = {
                privileged = "the operator's proxies program the node's routing table";
                capabilities.NET_ADMIN = "the proxies add routes";
              };
            };
            root = self.agent;
          };
      };
      podNeeds =
        (clusterWithApproval (
          logAgentApproval
          // {
            createdPods = {
              privileged = true;
              capabilities = [ "NET_ADMIN" ];
            };
          }
        ) package).instances.logging.agent._podNeeds;
      agent = builtins.head podNeeds.workloads;
    in
    (
      builtins.length podNeeds.workloads == 1
      && agent.kind == "DaemonSet"
      && agent.name == "agent"
      && agent.reasons == { hostPath = "reads pod logs under /var/log"; }
      &&
        map (n: n.control) agent.needs == [
          "hostPath"
          "capabilities"
        ]
      &&
        podNeeds.createdPods == {
          privileged = "the operator's proxies program the node's routing table";
          capabilities.NET_ADMIN = "the proxies add routes";
        }
    )
    || throw "pod needs collected wrongly: ${builtins.toJSON podNeeds}";

  pod-needs-created-pods-refused =
    let
      with' = reasons: {
        build =
          { self, scope, ... }:
          {
            agent = scope.mkDaemonSet {
              name = "agent";
              spec = {
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = scope.selectorLabels;
                  spec = logAgentSpec;
                };
              };
            };
            proxies = scope.createdPods { needs = reasons; };
            root = self.agent;
          };
      };
      # Refuse a call whose own shape is wrong, before `needs`.
      refusedArgs =
        args:
        refused {
          build =
            { self, scope, ... }:
            {
              agent = scope.mkResource {
                apiVersion = "v1";
                kind = "ConfigMap";
                name = "agent";
              };
              proxies = scope.createdPods args;
              root = self.agent;
            };
        };
    in
    (
      refused (with' {
        hostFiles = "reads logs";
      })
      # A control with values names each value.
      && refused (with' {
        hostPath = "reads logs";
      })
      && refused (with' {
        capabilities = { };
      })
      && refused (with' {
        privileged.yes = "programs the kernel";
      })
      && refused (with' {
        privileged = "";
      })
      && buildsWith (logAgentApproval // { createdPods.hostPath = [ "/var/log" ]; }) (with' {
        hostPath."/var/log" = "reads logs";
      })
      && builds (with' { })
    )
    && refusedArgs { privileged = "the old form, without `needs`"; }
    && refusedArgs { labels.app = 1; }
    && refusedArgs { labels = [ "app" ]; }
    && refusedArgs [ ]
    || throw "a wrong `scope.createdPods` was accepted, or a correct one refused";

  # A chart's workloads take reasons keyed by `<Kind>/<name>`, and get the
  # same checks as a builder call.
  pod-needs-helm =
    let
      reasons."DaemonSet/chart-agent".hostPath = "reads pod logs under /var/log";
      podNeeds = (clusterWith (chartPackage reasons)).instances.logging.agent._podNeeds;
    in
    (
      (builtins.head podNeeds.workloads).reasons == reasons."DaemonSet/chart-agent"
      && refused (chartPackage {
        "DaemonSet/other".hostPath = "reads logs";
      })
      && refused (chartPackage {
        "DaemonSet/chart-agent".privileged = "programs the kernel";
      })
      && builds (chartPackage { })
    )
    || throw "chart reasons were lost, or a wrong one accepted: ${builtins.toJSON podNeeds}";

  # SELinux values and sysctls that baseline refuses are needs. Allowed ones
  # are not.
  pod-needs-selinux-and-sysctls =
    let
      found = needsOf {
        spec = {
          securityContext = nonRoot // {
            seLinuxOptions.type = "container_t";
            sysctls = [
              {
                name = "net.ipv4.tcp_syncookies";
                value = "1";
              }
              {
                name = "net.core.somaxconn";
                value = "1024";
              }
            ];
          };
          containers = [
            {
              name = "c";
              securityContext.seLinuxOptions = {
                type = "spc_t";
                user = "system_u";
              };
            }
          ];
        };
      };
    in
    found == [
      "pod: sysctls=\"net.core.somaxconn\""
      "container 'c': seLinuxOptions=\"spc_t\""
      "container 'c': seLinuxOptions=\"user:system_u\""
    ]
    || throw "SELinux or sysctls read wrongly: ${builtins.toJSON found}";

  # A control with values takes one reason, or one reason per value. A
  # reason for a value the pods do not use is refused.
  pod-needs-keyed-reasons =
    (
      builds (agentPackage logAgentSpec { needs.hostPath."/var/log" = "reads pod logs"; })
      && refused (agentPackage logAgentSpec { needs.hostPath."/var/lib/agent" = "keeps state"; })
      && refused (agentPackage logAgentSpec { needs.hostPath = { }; })
      && builds (agentPackage logAgentSpec { needs.capabilities = "reads log files"; })
      && refused (agentPackage logAgentSpec { needs.privileged.yes = "programs the kernel"; })
    )
    || throw "keyed reasons were checked wrongly";

  # Reasons for a chart workload that `replaceResource` replaces are refused,
  # so they cannot be lost.
  pod-needs-helm-replaced =
    let
      package = needs: {
        build =
          { scope, ... }:
          let
            chart = stubHelm.importChart {
              inherit scope needs;
              chart = "/nix/store/00000000000000000000000000000000-chart";
              releaseName = "stub";
            };
            resources = chart.replaceResource "DaemonSet" "chart-agent" (
              scope.mkDaemonSet {
                name = "chart-agent";
                spec = {
                  selector.matchLabels.app = "chart-agent";
                  template = {
                    metadata.labels.app = "chart-agent";
                    spec = logAgentSpec;
                  };
                };
              }
            );
          in
          resources.mkParts { root = resources.get "DaemonSet" "chart-agent"; };
      };
    in
    (
      refused (package {
        "DaemonSet/chart-agent".hostPath = "reads pod logs under /var/log";
      })
      && builds (package { })
    )
    || throw "reasons for a replaced chart workload were accepted, or the replacement failed without them";
}
