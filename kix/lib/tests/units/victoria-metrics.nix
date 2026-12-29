# Tests for the alert rules of kix/packages/stable/victoria-metrics-operator,
# victoria-metrics-cluster, victoria-metrics-agent, and
# victoria-metrics-alert. Each renders a VMRule `<instance>-alerts`, and the
# last three render it only while their `prometheus` dependency is the
# VictoriaMetrics operator. Everything runs in namespace `monitoring`.
#
# Also the stack's network policy under the stub enforcer: the packages'
# policies for the operator's pods, and the scrape join's paths from
# vmagent to the scrape objects it selects (VMServiceScrapes, converted
# ServiceMonitors, and the operator's own VMServiceScrapes).
#
# Also the placement of the operator's pods: each CR above one replica
# carries topology spread at the availability level and a budget of one
# pod (victoria-metrics-operator/operand-placement.nix).

{
  lib,
  kixlib,
  mkCluster,
  manifests,
  dataVersionsOf,
  ofKind,
  byName,
  alertRulesOf,
  allSelect,
  prometheusStub,
  baseInstances,
  netpolOn,
  evalFails,
  containerBase,
  multiZone,
  singleNode,
  ...
}:

let
  operatorPackage = import ../../../packages/stable/victoria-metrics-operator;
  clusterPackage = import ../../../packages/stable/victoria-metrics-cluster;
  agentPackage = import ../../../packages/stable/victoria-metrics-agent;
  alertPackage = import ../../../packages/stable/victoria-metrics-alert;

  ns = ''namespace="monitoring"'';

  # The operator `vm-operator`, which holds the `prometheus` alias, and the
  # three operand packages with their configs. `prometheus` is the
  # operands' `prometheus` dependency: "operator" leaves the alias to
  # resolve to the operator, "stub" wires a prometheus-operator stand-in,
  # and "none" takes the alias off the operator so nothing provides it.
  vmStack = args: manifests (vmCluster args);
  vmCluster =
    {
      operatorConfig ? { },
      clusterConfig ? { },
      agentConfig ? { },
      alertConfig ? { },
      prometheus ? "operator",
      extra ? [ ],
    }:
    let
      deps = ref: if prometheus == "stub" then { prometheus = ref.monitoring.prom; } else { };
    in
    mkCluster (
      extra
      ++ [
        (
          { ref, ... }:
          {
            instances.monitoring = {
              vm-operator = {
                package = operatorPackage;
                config = operatorConfig;
              }
              // lib.optionalAttrs (prometheus == "none") {
                aliases = lib.mkForce [ "vmOperator" ];
              };
              vm-cluster = {
                package = clusterPackage;
                config = clusterConfig;
                deps = deps ref;
              };
              vm-agent = {
                package = agentPackage;
                config = agentConfig;
                deps = deps ref;
              };
              vm-alert = {
                package = alertPackage;
                config = alertConfig;
                deps = deps ref;
              };
            }
            // lib.optionalAttrs (prometheus == "stub") {
              prom = {
                package = prometheusStub;
                aliases = lib.mkForce [ ];
              };
            };
          }
        )
      ]
    );

  vmRules = alertRulesOf "VMRule";
  hasAll = names: rules: lib.all (n: rules ? ${n}) names;
  hasNone = names: rules: !lib.any (n: rules ? ${n}) names;

  # An app in namespace `apps` with a Deployment, a Service over it, and a
  # ServiceMonitor over the Service on port 8080.
  # A Deployment whose container sets the environment variables `env`.
  envWorkload = env: {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        deployment = scope.mkDeployment {
          name = "other";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec.containers = [
                (
                  {
                    name = "other";
                    image = "example/other:1";
                    env = lib.mapAttrsToList (name: value: { inherit name value; }) env;
                  }
                  // containerBase
                )
              ];
            };
          };
        };
        root.resource = self.deployment;
      };
  };

  scrapedApp = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        prometheus,
        ...
      }:
      {
        deployment = scope.mkDeployment {
          name = "web";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec.containers = [
                (
                  {
                    name = "web";
                    image = "example/web:1";
                    ports = [ { containerPort = 8080; } ];
                  }
                  // containerBase
                )
              ];
            };
          };
        };
        service = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "web";
          labels = scope.selectorLabels;
          spec = {
            selector = scope.selectorLabels;
            ports = [ { port = 8080; } ];
          };
        };
        serviceMonitor = prometheus.out.mkServiceMonitor scope {
          name = "web";
          labels.team = "apps";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            endpoints = [ { targetPort = 8080; } ];
          };
        };
        root = {
          resource = self.deployment;
          requires = [
            self.service
            self.serviceMonitor
          ];
        };
      };
  };

  # The stack under the stub enforcer, with `scrapedApp` in `apps`, and with
  # prometheus-default-rules when `defaultRules` is its config.
  netpolStack =
    {
      defaultRules ? null,
      ...
    }@args:
    vmCluster (
      removeAttrs args [ "defaultRules" ]
      // {
        extra = [
          { instances.dns = baseInstances.instances.dns; }
          netpolOn
          { instances.apps.web.package = scrapedApp; }
        ]
        ++ lib.optional (defaultRules != null) (
          { ref, ... }:
          {
            namespaces.kube-system = { };
            instances.monitoring.default-rules = {
              package = import ../../../packages/experimental/prometheus-default-rules;
              deps.prometheusOperator = ref.monitoring.vm-operator;
              config = defaultRules;
            };
          }
        );
      }
    );
  cnps = cluster: ofKind "CiliumNetworkPolicy" (manifests cluster);
  policy = name: cluster: byName name (cnps cluster);
  scrapeEgress = policy "vmagent-vm-agent-scrape-egress";
  # The service egress rule of a policy to pods with `app.kubernetes.io/name`
  # `app`, or null.
  egressTo =
    app: p:
    if p == null then
      null
    else
      lib.findFirst (
        r: r.stubRule == "service-egress" && (r.selector."app.kubernetes.io/name" or null) == app
      ) null (p.spec.egress or [ ]);
  portsOf = r: map (p: p.port) r.ports;
  warningsOf = cluster: map (w: w.message) cluster.diagnostics.warnings;
  show = builtins.toJSON;
in
{
  # The operator is the `prometheus` provider itself, so its rules need
  # only metrics on.
  victoria-metrics-operator-alerts =
    let
      on = vmRules "vm-operator" (vmStack { });
    in
    (
      allSelect ''${ns},job="vm-operator"'' on
      && hasAll [ "VMOperatorDown" "VMOperatorReconcileErrors" ] on
      &&
        vmRules "vm-operator" (vmStack {
          operatorConfig.metrics.enabled = false;
        }) == null
    )
    || throw "victoria-metrics-operator alerts: ${builtins.toJSON (builtins.attrNames on)}";

  # Each rule selects vmstorage or vminsert by job. VMStorageReplicationLost
  # needs more vmstorage nodes than the replication factor, and
  # VMInsertIncompleteReplication a factor above 1.
  victoria-metrics-cluster-alerts =
    let
      rulesOf = clusterConfig: args: vmRules "vm-cluster" (vmStack ({ inherit clusterConfig; } // args));
      sized =
        rf: nodes:
        rulesOf {
          replicationFactor = rf;
          vmstorage.replicaCount = nodes;
        } { };
      wide = sized 2 3;
      selects =
        r:
        lib.hasInfix ''${ns},job="vmstorage-vm-cluster"'' r.expr
        || lib.hasInfix ''${ns},job="vminsert-vm-cluster"'' r.expr;
    in
    (
      wide != null
      && lib.all selects (lib.attrValues wide)
      && hasAll [
        "VMInsertDown"
        "VMStorageReplicationLost"
        "VMInsertIncompleteReplication"
      ] wide
      && hasNone [ "VMStorageReplicationLost" ] (sized 2 2)
      && (sized 2 2) ? VMInsertIncompleteReplication
      && (sized 1 3) ? VMStorageReplicationLost
      && hasNone [ "VMInsertIncompleteReplication" ] (sized 1 3)
      && hasNone [ "VMStorageReplicationLost" "VMInsertIncompleteReplication" ] (sized 1 1)
      && rulesOf { metrics.enabled = false; } { } == null
      && rulesOf { } { prometheus = "stub"; } == null
      && rulesOf { } { prometheus = "none"; } == null
    )
    || throw "victoria-metrics-cluster alerts: ${builtins.toJSON (builtins.attrNames wide)}";

  victoria-metrics-agent-alerts =
    let
      rulesOf = args: vmRules "vm-agent" (vmStack args);
      on = rulesOf { };
    in
    (
      allSelect ''${ns},job="vmagent-vm-agent"'' on
      && on ? VMAgentDown
      && rulesOf { agentConfig.metrics.enabled = false; } == null
      && rulesOf { prometheus = "stub"; } == null
      && rulesOf { prometheus = "none"; } == null
    )
    || throw "victoria-metrics-agent alerts: ${builtins.toJSON (builtins.attrNames on)}";

  # Every rule but Watchdog selects vmalert or Alertmanager by job; Watchdog
  # is `vector(1)` and carries the namespace as a label instead.
  # VMAlertmanagerMembersInconsistent needs more than one Alertmanager.
  victoria-metrics-alert-alerts =
    let
      rulesOf = args: vmRules "vm-alert" (vmStack args);
      pair = rulesOf { alertConfig.alertmanager.replicaCount = 2; };
      single = rulesOf { alertConfig.alertmanager.replicaCount = 1; };
      selects =
        r:
        lib.hasInfix ''${ns},job="vmalert-vm-alert"'' r.expr
        || lib.hasInfix ''${ns},job="vmalertmanager-vm-alert"'' r.expr;
    in
    (
      lib.all selects (lib.attrValues (removeAttrs pair [ "Watchdog" ]))
      && pair.Watchdog.labels.namespace == "monitoring"
      && pair ? VMAlertmanagerMembersInconsistent
      && single ? VMAlertRuleErrors
      && !(single ? VMAlertmanagerMembersInconsistent)
      && rulesOf { alertConfig.metrics.enabled = false; } == null
      && rulesOf { prometheus = "stub"; } == null
      && rulesOf { prometheus = "none"; } == null
    )
    || throw "victoria-metrics-alert alerts: ${builtins.toJSON (builtins.attrNames pair)}";

  # vminsert and vmselect reach vmstorage on their own ports, and vmstorage
  # admits each from its own component only.
  victoria-metrics-cluster-component-policies =
    let
      c = netpolStack { };
      storage = policy "vm-cluster-vmstorage" c;
      insert = egressTo "vmstorage" (policy "vm-cluster-vminsert" c);
      select = egressTo "vmstorage" (policy "vm-cluster-vmselect" c);
      callers = map (r: {
        caller = r.callerSelector."app.kubernetes.io/name";
        ports = portsOf r;
      }) storage.spec.ingress;
    in
    (
      portsOf insert == [ 8400 ]
      && portsOf select == [ 8401 ]
      &&
        callers == [
          {
            caller = "vminsert";
            ports = [ 8400 ];
          }
          {
            caller = "vmselect";
            ports = [ 8401 ];
          }
        ]
    )
    || throw "vmcluster policies: ${
      show [
        insert
        select
        storage
      ]
    }";

  # With vmstorage.vmBackup, vmbackupmanager in the vmstorage pods reaches
  # the store outside the cluster: on customS3Endpoint's port, else 443. A
  # local `fs://` destination and a cluster without backups open nothing.
  victoria-metrics-cluster-backup-egress =
    let
      worldPorts =
        vmBackup:
        let
          storage = policy "vm-cluster-vmstorage" (
            netpolStack (
              lib.optionalAttrs (vmBackup != null) { clusterConfig.extraSpec.vmstorage.vmBackup = vmBackup; }
            )
          );
        in
        builtins.concatMap (
          r: lib.optionals (r.stubRule == "intent-egress" && r.to == "world") (portsOf r)
        ) storage.spec.egress;
      s3 = worldPorts { destination = "s3://backups/vm"; };
      custom = worldPorts {
        destination = "s3://backups/vm";
        customS3Endpoint = "http://minio.example.com:9000";
      };
      noDestination = worldPorts { customS3Endpoint = "http://minio.example.com:9000"; };
      local = worldPorts { destination = "fs:///backups"; };
      none = worldPorts null;
    in
    (s3 == [ 443 ] && custom == [ 9000 ] && noDestination == [ 9000 ] && local == [ ] && none == [ ])
    || throw "vmstorage backup egress: ${
      show [
        s3
        custom
        noDestination
        local
        none
      ]
    }";

  # A customS3Endpoint inside the cluster is refused only where egress is
  # enforced (K0607), and the refusal's fix, a platform intent that opens
  # the store to the vmstorage pods, makes the build pass.
  victoria-metrics-cluster-backup-in-cluster-store =
    let
      backup.clusterConfig.extraSpec.vmstorage.vmBackup = {
        destination = "s3://backups/vm";
        customS3Endpoint = "http://minio.store.svc:9000";
      };
      intent.networkPolicy.platformIntents.vmbackup-store = {
        namespace = "monitoring";
        podSelector."app.kubernetes.io/name" = "vmstorage";
        egress = [
          {
            to = "all-pods";
            ports = [
              {
                port = 9000;
                protocol = "TCP";
              }
            ];
          }
        ];
      };
      enforcedWith =
        modules:
        vmCluster (
          backup
          // {
            extra = [
              { instances.dns = baseInstances.instances.dns; }
              netpolOn
            ]
            ++ modules;
          }
        );
      withIntent = enforcedWith [ intent ];
      storage = policy "vm-cluster-vmstorage" withIntent;
      worldRules = builtins.filter (r: (r.to or null) == "world") (storage.spec.egress or [ ]);
    in
    (
      !evalFails (vmCluster backup)
      && evalFails (enforcedWith [ ])
      && !evalFails withIntent
      && worldRules == [ ]
    )
    || throw "vmstorage in-cluster store: ${show worldRules}";

  # The agent reaches the operator's own scrape objects for every operand,
  # with the config-reloader port where a sidecar runs, and each operand
  # admits the agent. A disabled self-scrape opens nothing.
  victoria-metrics-agent-scrapes-operand-self-scrapes =
    let
      c = netpolStack { };
      p = scrapeEgress c;
      ports = app: portsOf (egressTo app p);
      off = scrapeEgress (netpolStack {
        clusterConfig.extraSpec.vmstorage.disableSelfServiceScrape = true;
      });
      storageIngress = builtins.filter (
        m: lib.hasPrefix "monitoring-vmagent-vm-agent-scrape-svc-vmstorage-vm-cluster-" m.metadata.name
      ) (cnps c);
    in
    (
      ports "vmstorage" == [ "8482" ]
      && ports "vmselect" == [ "8481" ]
      && ports "vminsert" == [ "8480" ]
      &&
        ports "vmagent" == [
          "8429"
          "8435"
        ]
      &&
        ports "vmalert" == [
          "8080"
          "8435"
        ]
      &&
        ports "vmalertmanager" == [
          "9093"
          "8435"
        ]
      && builtins.length storageIngress == 1
      && egressTo "vmstorage" off == null
      && egressTo "vmselect" off != null
    )
    || throw "vmagent self scrapes: ${show p}";

  # The operator moves the config-reloader to the port of `http.listenAddr`
  # in configReloaderExtraArgs, and keeps 8435 when the value has no valid
  # port.
  victoria-metrics-agent-scrapes-moved-config-reloader =
    let
      ports =
        addr:
        portsOf (
          egressTo "vmagent" (
            scrapeEgress (netpolStack {
              agentConfig.extraSpec.configReloaderExtraArgs."http.listenAddr" = addr;
            })
          )
        );
    in
    (
      ports ":9435" == [
        "8429"
        "9435"
      ]
      &&
        ports "[::]:9436" == [
          "8429"
          "9436"
        ]
      &&
        ports "9437" == [
          "8429"
          "8435"
        ]
    )
    || throw "moved config-reloader: ${show (ports ":9435")}";

  # A ServiceMonitor reaches the agent through the operator's converter,
  # and not once the converter is off.
  victoria-metrics-agent-scrapes-converted-service-monitor =
    let
      on = egressTo "web" (scrapeEgress (netpolStack { }));
      off = egressTo "web" (
        scrapeEgress (netpolStack {
          operatorConfig.convert.serviceMonitors = false;
        })
      );
    in
    (on != null && on.namespace == "apps" && portsOf on == [ "8080" ] && off == null)
    || throw "converted ServiceMonitor: on ${show on}, off ${show off}";

  # The operator reads its boolean variables with Go's strconv.ParseBool.
  # A workload outside the package, such as another operator install, may
  # write the converter variable as "T"; the package's own operator turns
  # the converter off here.
  victoria-metrics-operator-variables-read-as-go-booleans =
    let
      converterSetTo =
        value:
        egressTo "web" (
          scrapeEgress (vmCluster {
            operatorConfig.convert.serviceMonitors = false;
            extra = [
              { instances.dns = baseInstances.instances.dns; }
              netpolOn
              { instances.apps.web.package = scrapedApp; }
              {
                instances.apps.other-operator.package = envWorkload {
                  VM_ENABLEDPROMETHEUSCONVERTER_SERVICESCRAPE = value;
                };
              }
            ];
          })
        );
      selfScrapesSetTo =
        value:
        egressTo "vmstorage" (
          scrapeEgress (netpolStack {
            operatorConfig.env = [
              {
                name = "VM_DISABLESELFSERVICESCRAPECREATION";
                inherit value;
              }
            ];
          })
        );
    in
    (
      converterSetTo "T" != null
      && converterSetTo "1" != null
      && converterSetTo "0" == null
      && selfScrapesSetTo "TRUE" == null
      && selfScrapesSetTo "1" == null
      && selfScrapesSetTo "false" != null
    )
    || throw "operator variables are not read as Go booleans";

  # With both selectors unset, selectAllByDefault decides. An object
  # selector alone reads only the agent's namespace, and a namespace
  # selector reads the namespaces it matches.
  victoria-metrics-agent-scrape-selection =
    let
      webWith =
        agentConfig:
        egressTo "web" (
          scrapeEgress (netpolStack {
            inherit agentConfig;
          })
        );
      none = scrapeEgress (netpolStack {
        agentConfig.selectAllByDefault = false;
      });
      ownNamespace = webWith {
        extraSpec.serviceScrapeSelector.matchLabels.team = "apps";
      };
      appsNamespace = webWith {
        extraSpec = {
          serviceScrapeSelector.matchLabels.team = "apps";
          serviceScrapeNamespaceSelector = { };
        };
      };
      otherTeam = webWith {
        extraSpec = {
          serviceScrapeSelector.matchLabels.team = "platform";
          serviceScrapeNamespaceSelector = { };
        };
      };
    in
    (none == null && ownNamespace == null && appsNamespace != null && otherTeam == null)
    || throw "selection: ${
      show [
        none
        ownNamespace
        appsNamespace
        otherTeam
      ]
    }";

  # vmalert notifies Alertmanager on its port, 9093 unless
  # alertmanager.extraSpec sets another, and Alertmanager admits it.
  victoria-metrics-alert-notifier-policies =
    let
      c = netpolStack { };
      notify = egressTo "vmalertmanager" (policy "vm-alert-vmalert" c);
      am = policy "vm-alert-vmalertmanager" c;
      fromAlertIn =
        p:
        lib.findFirst (
          r: r.stubRule == "caller-ingress" && r.callerSelector."app.kubernetes.io/name" == "vmalert"
        ) null p.spec.ingress;
      fromAlert = fromAlertIn am;
      # alertmanager.extraSpec moves the port, as the self-scrape reads it.
      moved = netpolStack { alertConfig.alertmanager.extraSpec.port = "9095"; };
      movedNotify = egressTo "vmalertmanager" (policy "vm-alert-vmalert" moved);
      movedFromAlert = fromAlertIn (policy "vm-alert-vmalertmanager" moved);
    in
    (
      notify != null
      && portsOf notify == [ 9093 ]
      && fromAlert != null
      && portsOf fromAlert == [ 9093 ]
      && portsOf movedNotify == [ 9095 ]
      && portsOf movedFromAlert == [ 9095 ]
    )
    || throw "notifier policies: ${
      show [
        notify
        am
      ]
    }";

  # prometheus-default-rules with this operator reads three paths of every
  # node through VMNodeScrapes, with the labels its rules match, and the
  # scrape policy opens the kubelet's port. It leaves out the rules about
  # prometheus-operator, and the Watchdog that victoria-metrics-alert has. The
  # config-reloader's alert reads the series of this operator's sidecar.
  victoria-metrics-default-rules =
    let
      with' =
        config:
        netpolStack {
          alertConfig = { };
          defaultRules = config;
        };
      cluster = with' { };
      scrapes = ofKind "VMNodeScrape" (manifests cluster);
      rules = map (m: m.metadata.name) (ofKind "PrometheusRule" (manifests cluster));
      general = builtins.toJSON (byName "default-rules-general.rules" (manifests cluster));
      labelsOf =
        s:
        builtins.listToAttrs (
          map (r: lib.nameValuePair r.targetLabel r.replacement) (
            builtins.filter (r: r ? replacement) s.spec.relabelConfigs
          )
        );
      nodeEgress =
        c: builtins.filter (r: r.stubRule == "host-network-egress") (scrapeEgress c).spec.egress;
      noPort = with' { monitors.kubelet.enabled = false; };
      # The rules select by `job`, so a list of the user keeps it.
      relabelled = with' {
        monitors.kubelet.endpoint.relabelings = [
          {
            targetLabel = "site";
            replacement = "a";
          }
        ];
      };
    in
    (
      map (s: s.spec.path or "/metrics") scrapes == [
        "/metrics/cadvisor"
        "/metrics"
        "/metrics/probes"
      ]
      && lib.all (s: s.spec.port == "10250" && s.spec ? relabelConfigs) scrapes
      && lib.all (
        s:
        labelsOf s == {
          job = "kubelet";
          namespace = "kube-system";
        }
      ) scrapes
      && lib.all (
        s:
        labelsOf s == {
          site = "a";
          job = "kubelet";
          namespace = "kube-system";
        }
      ) (ofKind "VMNodeScrape" (manifests relabelled))
      && builtins.elem [ 10250 ] (map portsOf (nodeEgress cluster))
      && !(builtins.elem [ 10250 ] (map portsOf (nodeEgress noPort)))
      && !(builtins.any (lib.hasInfix "VMNodeScrape") (warningsOf cluster))
      && builtins.elem "default-rules-kubernetes-apps" rules
      && !(builtins.elem "default-rules-prometheus-operator" rules)
      && lib.hasInfix "TargetDown" general
      && !(lib.hasInfix "Watchdog" general)
      && lib.hasInfix "(configreloader_last_reload_successful" (
        builtins.toJSON (byName "default-rules-config-reloaders" (manifests cluster))
      )
    )
    || throw "default rules: ${
      show {
        inherit rules;
        egress = scrapeEgress cluster;
      }
    }";

  # Targets Kix does not read are named in a warning.
  victoria-metrics-agent-warns-on-inline-scrape-config =
    let
      warned = warningsOf (netpolStack {
        agentConfig.extraSpec.inlineScrapeConfig = "- job_name: static";
      });
      plain = warningsOf (netpolStack { });
      says = builtins.any (lib.hasInfix "VMAgent monitoring/vm-agent sets spec.inlineScrapeConfig");
    in
    (says warned && !(says plain)) || throw "inline scrape config warnings: ${show warned}";

  # Under "zone", every component above one replica spreads hard across
  # zones and across nodes, and gets a budget of one pod. A single
  # replica gets neither. The components the operator runs as Deployments
  # (vminsert, vmalert) roll out without a surge pod and count only pods of
  # their own revision, and the StatefulSets get neither field.
  victoria-metrics-placement-zone =
    let
      ms = vmStack {
        extra = [
          multiZone
          { cluster.availability.default = "zone"; }
        ];
        agentConfig.replicaCount = 1;
      };
      vmc = (byName "vm-cluster" (ofKind "VMCluster" ms)).spec;
      agent = (byName "vm-agent" (ofKind "VMAgent" ms)).spec;
      am = (byName "vm-alert" (ofKind "VMAlertmanager" ms)).spec;
      vmalert = (byName "vm-alert" (ofKind "VMAlert" ms)).spec;
      noSurge = {
        maxSurge = 0;
        maxUnavailable = 1;
      };
      deploymentLike =
        spec:
        spec.rollingUpdate == noSurge
        && builtins.all (c: !(c ? matchLabelKeys)) spec.topologySpreadConstraints;
      statefulLike =
        spec:
        !(spec ? rollingUpdate) && builtins.all (c: !(c ? matchLabelKeys)) spec.topologySpreadConstraints;
      whenOf = key: c: map (x: x.whenUnsatisfiable) (builtins.filter (x: x.topologyKey == key) c);
      zoneHard =
        spec:
        whenOf "topology.kubernetes.io/zone" spec.topologySpreadConstraints == [ "DoNotSchedule" ]
        && whenOf "kubernetes.io/hostname" spec.topologySpreadConstraints == [ "DoNotSchedule" ]
        && spec.podDisruptionBudget == { maxUnavailable = 1; };
    in
    (
      zoneHard vmc.vmstorage
      && zoneHard vmc.vmselect
      && zoneHard vmc.vminsert
      && zoneHard am
      && zoneHard vmalert
      && deploymentLike vmc.vminsert
      && deploymentLike vmalert
      && statefulLike vmc.vmstorage
      && statefulLike vmc.vmselect
      && statefulLike am
      && !(agent ? topologySpreadConstraints)
      && !(agent ? rollingUpdate)
      && !(agent ? podDisruptionBudget)
      && !(vmc.vmstorage ? affinity)
    )
    || throw "placement under zone: ${
      builtins.toJSON {
        inherit (vmc) vmstorage vminsert;
        inherit agent vmalert;
      }
    }";

  # A component whose `hpa` sets the replica count is autoscaled: at
  # `node` it gets the spread, the budget, and, run as a Deployment, a
  # rollout that starts no surge pod, even with replicaCount = 1.
  victoria-metrics-placement-hpa-autoscaled =
    let
      hpa = {
        minReplicas = 1;
        maxReplicas = 4;
      };
      ms = vmStack {
        extra = [
          {
            cluster.capabilities.multiNode = true;
            cluster.availability.default = "node";
          }
        ];
        clusterConfig = {
          vminsert.replicaCount = 1;
          vmselect.replicaCount = 1;
          extraSpec.vminsert.hpa = hpa;
          extraSpec.vmselect.hpa = hpa;
        };
        agentConfig = {
          replicaCount = 1;
          extraSpec.hpa = hpa;
        };
      };
      vmc = (byName "vm-cluster" (ofKind "VMCluster" ms)).spec;
      agent = (byName "vm-agent" (ofKind "VMAgent" ms)).spec;
      limited =
        spec:
        builtins.any (
          c: c.topologyKey == "kubernetes.io/hostname" && c.whenUnsatisfiable == "DoNotSchedule"
        ) (spec.topologySpreadConstraints or [ ])
        && spec.podDisruptionBudget == { maxUnavailable = 1; };
      noSurge = spec: spec.rollingUpdate.maxSurge == 0;
    in
    (
      limited vmc.vminsert
      && noSurge vmc.vminsert
      && limited vmc.vmselect
      && limited agent
      && noSurge agent
    )
    || throw "hpa-scaled components: ${
      builtins.toJSON {
        inherit (vmc) vminsert vmselect;
        inherit agent;
      }
    }";

  # A single-node cluster has nothing to spread over.
  victoria-metrics-placement-single-node =
    let
      ms = vmStack {
        extra = [ singleNode ];
        clusterConfig.vmstorage.replicaCount = 2;
      };
      vmstorage = (byName "vm-cluster" (ofKind "VMCluster" ms)).spec.vmstorage;
    in
    (
      !(vmstorage ? topologySpreadConstraints) && vmstorage.podDisruptionBudget == { maxUnavailable = 1; }
    )
    || throw "placement on one node: ${builtins.toJSON vmstorage}";

  # extraSpec may replace a component's spread with its own, which must
  # still keep the replicas apart as Kix's does: a loose one is refused
  # ([K3077]), one that keeps the zone limit and adds a rack is kept. A
  # surging vminsert or vmalert rollout is refused at `zone` ([K1335]).
  victoria-metrics-placement-extra-spec-replaces =
    let
      zoned = [
        multiZone
        { cluster.availability.default = "zone"; }
      ];
      rack = {
        topologyKey = "example.com/rack";
        maxSkew = 1;
        whenUnsatisfiable = "ScheduleAnyway";
        labelSelector.matchLabels.app = "x";
      };
      own =
        kixlib.availability.spreadConstraints {
          level = "zone";
          selector = {
            "app.kubernetes.io/name" = "vmstorage";
            "app.kubernetes.io/instance" = "vm-cluster";
          };
          topology = {
            zoneKey = "topology.kubernetes.io/zone";
            hostKey = "kubernetes.io/hostname";
            failureDomainKeys = [
              "topology.kubernetes.io/zone"
              "kubernetes.io/hostname"
            ];
          };
        }
        ++ [ rack ];
      ms = vmStack {
        extra = zoned;
        clusterConfig.extraSpec.vmstorage.topologySpreadConstraints = own;
      };
      surging.rollingUpdate.maxSurge = 1;
    in
    (
      (byName "vm-cluster" (ofKind "VMCluster" ms)).spec.vmstorage.topologySpreadConstraints == own
      && evalFails (vmCluster {
        extra = zoned;
        clusterConfig.extraSpec.vmstorage.topologySpreadConstraints = [ rack ];
      })
      && evalFails (vmCluster {
        extra = zoned;
        clusterConfig.extraSpec.vminsert = surging;
      })
      && evalFails (vmCluster {
        extra = zoned;
        alertConfig.extraSpec = surging;
      })
      && !evalFails (vmCluster {
        extra = zoned;
        clusterConfig.extraSpec.vminsert.updateStrategy = "Recreate";
      })
    )
    || throw "extraSpec placement: a loose spread or a surge built, or a valid spread was lost";

  # Another scheduler may not apply the spread, so at `node` a component
  # with several replicas may not name one in extraSpec.
  victoria-metrics-placement-scheduler-checked =
    let
      atNode = [
        {
          cluster.capabilities.multiNode = true;
          cluster.availability.default = "node";
        }
      ];
    in
    (
      evalFails (vmCluster {
        extra = atNode;
        clusterConfig.extraSpec.vminsert.schedulerName = "other";
      })
      && evalFails (vmCluster {
        extra = atNode;
        agentConfig.extraSpec.schedulerName = "other";
      })
      && !evalFails (vmCluster {
        extra = atNode;
      })
    )
    || throw "a VictoriaMetrics component with another scheduler built at node";

  # Only the releases that changed the storage format count, so an upgrade
  # between two others changes no data version.
  victoria-metrics-cluster-data-version =
    let
      of =
        tag:
        (dataVersionsOf (vmStack {
          clusterConfig.clusterVersion = tag;
        }))."VMCluster/vm-cluster" or null;
      got = map of [
        "v1.160.2-cluster"
        "v1.158.0-cluster"
        "v1.157.4-cluster"
        "v1.91.3-cluster"
        "v1.89.0-cluster"
        "latest"
      ];
    in
    got == [
      "1.158"
      "1.158"
      "1.92"
      "1.90"
      null
      null
    ]
    || throw "victoria-metrics-cluster data versions: ${builtins.toJSON got}";
}
