# Tests for the scrape policies of the netpol plugin
# (kix/lib/plugins/netpol/scrape.nix) with the real prometheus-operator and
# prometheus packages: the server's egress to every target it selects, the
# target-side ingress, host-network targets, named ports, the Prometheus
# selectors, `networkPolicy.directions` and `defaultDeny`, namespace
# selection, two servers, the warnings for targets Kix cannot open, and the
# remote-write egress that the Prometheus CRD's `factBehavior` derives.

{
  lib,
  mkCluster,
  baseInstances,
  netpolOn,
  manifests,
  ofKind,
  byName,
  containerBase,
  operatorDeployment,
  kixKeys,
  evalFails,
  ...
}:

let
  # Build an operand policy from a whole Cilium spec, as the enforcer
  # renders one. `kix.operandPolicy` selects pods by labels only, and these
  # tests need `matchExpressions`.
  specPolicy =
    scope:
    {
      name,
      spec,
      operandOf ? null,
    }:
    if scope.networkPolicyEnforcer == null then
      null
    else
      scope.networkPolicyEnforcer.netpol.mkPolicy {
        mkResource = scope.mkResource;
        extraArgs = {
          inherit name spec;
          annotations = lib.optionalAttrs (operandOf != null) { ${kixKeys.operandOf} = operandOf; };
          labels.${kixKeys.policyType} = "operator-managed-workload";
          extraDeps = [ ];
        };
      };

  pkg = name: (import ../../../packages/by-level.nix { inherit lib; }).byName.${name};

  # A Deployment with a named metrics port behind a Service whose
  # targetPort is that name, a ServiceMonitor over the Service, and a
  # PodMonitor with a port number over pods an operator would create (no Kix
  # workload carries their labels).
  scraped = {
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
                    ports = [
                      {
                        name = "metrics";
                        containerPort = 8080;
                      }
                    ];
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
            ports = [
              {
                name = "metrics";
                port = 80;
                targetPort = "metrics";
              }
            ];
          };
        };
        serviceMonitor = prometheus.out.mkServiceMonitor scope {
          name = "web";
          labels.team = "apps";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            endpoints = [ { port = "metrics"; } ];
          };
        };
        podMonitor = prometheus.out.mkPodMonitor scope {
          name = "operand";
          spec = {
            selector.matchLabels.app = "operand";
            podMetricsEndpoints = [ { portNumber = 9187; } ];
          };
        };
        root = {
          resource = self.deployment;
          requires = [
            self.service
            self.serviceMonitor
            self.podMonitor
          ];
        };
      };
  };

  configMap = scope: name: {
    cm = scope.mkResource {
      apiVersion = "v1";
      kind = "ConfigMap";
      inherit name;
    };
  };

  # Stands in for a custom resource whose operator creates the `app=operand`
  # pods, with an operand policy on `endpointSelector` that admits only
  # their peers.
  operandPeers = operandPeersOn { matchLabels.app = "operand"; };
  operandPeersOn =
    endpointSelector:
    { ... }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        configMap scope "operand-cr"
        // {
          operator = operatorDeployment scope;
          peers = specPolicy scope {
            name = "operand-peers";
            operandOf = "apps/Deployment/operator";
            spec = {
              inherit endpointSelector;
              ingress = [ { fromEndpoints = [ { matchLabels.app = "operand"; } ]; } ];
            };
          };
          root = {
            resource = self.cm;
            requires = lib.optional (self.peers != null) self.peers;
          };
        };
    };

  # A Deployment `main` selected by the instance's labels, whose pods also
  # carry `role=server`, scraped through a Service and ServiceMonitor or
  # through a PodMonitor. `target` gives the target's selector from the
  # instance's labels and `role` (by default both). `twoWorkloads` puts a second
  # Deployment, with a selector of its own, behind the target. `sibling`
  # adds a Deployment `worker` whose pods carry the instance's labels but
  # not `role`, and a policy on `role=server` that isolates main's pods.
  labelled =
    {
      target ? (instance: instance // { role = "server"; }),
      twoWorkloads ? false,
      sibling ? false,
      podMonitor ? false,
    }:
    {
      meta.version = "test";
      build =
        {
          self,
          scope,
          prometheus,
          ...
        }:
        let
          server = {
            role = "server";
          };
          selector = target scope.selectorLabels;
          deployment =
            name: matchLabels: podLabels:
            scope.mkDeployment {
              inherit name;
              spec = {
                selector = { inherit matchLabels; };
                template = {
                  metadata.labels = podLabels;
                  spec.containers = [
                    (
                      {
                        inherit name;
                        image = "example/server:1";
                        ports = [ { containerPort = 9100; } ];
                      }
                      // containerBase
                    )
                  ];
                };
              };
            };
          other = scope.selectorLabels // {
            part = "other";
          };
          worker = scope.selectorLabels // {
            part = "worker";
          };
        in
        {
          main = deployment "main" scope.selectorLabels (scope.selectorLabels // server);
          other = if twoWorkloads then deployment "other" other (other // server) else null;
          worker = if sibling then deployment "worker" worker worker else null;
          peers =
            if sibling then
              specPolicy scope {
                name = "server-peers";
                spec = {
                  endpointSelector.matchLabels = scope.selectorLabels // server;
                  ingress = [ { fromEndpoints = [ { matchLabels = scope.selectorLabels // server; } ]; } ];
                };
              }
            else
              null;
          service = scope.mkResource {
            apiVersion = "v1";
            kind = "Service";
            name = "server";
            labels = scope.selectorLabels;
            spec = {
              inherit selector;
              ports = [ { port = 9100; } ];
            };
          };
          monitor =
            if podMonitor then
              prometheus.out.mkPodMonitor scope {
                name = "server";
                spec = {
                  selector.matchLabels = selector;
                  podMetricsEndpoints = [ { portNumber = 9100; } ];
                };
              }
            else
              prometheus.out.mkServiceMonitor scope {
                name = "server";
                spec = {
                  selector.matchLabels = scope.selectorLabels;
                  endpoints = [ { targetPort = 9100; } ];
                };
              };
          root = {
            resource = self.main;
            requires = [
              self.service
              self.monitor
            ]
            ++ lib.optional twoWorkloads self.other
            ++ lib.optional sibling self.worker
            ++ lib.optional (sibling && self.peers != null) self.peers;
          };
        };
    };

  # A namespace with custom resources only.
  crOnly = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      configMap scope "listener-cr"
      // {
        root = self.cm;
      };
  };

  # A package with one PodMonitor and no workload.
  podMonitorOnly = name: spec: {
    meta.version = "test";
    build =
      {
        self,
        scope,
        prometheus,
        ...
      }:
      {
        podMonitor = prometheus.out.mkPodMonitor scope { inherit name spec; };
        root = self.podMonitor;
      };
  };

  # A Service without a selector, whose Endpoints object is written by hand.
  # Its second subset has no address that is ready.
  handwrittenEndpoints = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        prometheus,
        ...
      }:
      let
        labels = scope.selectorLabels;
      in
      {
        service = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "outside";
          inherit labels;
          spec.ports = [
            {
              name = "metrics";
              port = 9400;
            }
          ];
        };
        endpoints = scope.mkResource {
          apiVersion = "v1";
          kind = "Endpoints";
          name = "outside";
          extra.subsets = [
            {
              addresses = [ { ip = "10.0.0.20"; } ];
              ports = [
                {
                  name = "metrics";
                  port = 9400;
                }
              ];
            }
            {
              notReadyAddresses = [ { ip = "10.0.0.21"; } ];
              ports = [
                {
                  name = "metrics";
                  port = 9401;
                }
              ];
            }
          ];
        };
        serviceMonitor = prometheus.out.mkServiceMonitor scope {
          name = "outside";
          spec = {
            selector.matchLabels = labels;
            endpoints = [ { port = "metrics"; } ];
          };
        };
        root = {
          resource = self.service;
          requires = [
            self.endpoints
            self.serviceMonitor
          ];
        };
      };
  };

  # A Deployment whose pods carry `tier=api` beside the Service selector, a
  # ServiceMonitor over the Service, and an ingress policy with
  # `endpointSelector` that admits only the pods' peers.
  tiered = endpointSelector: {
    meta.version = "test";
    build =
      {
        self,
        scope,
        kix,
        prometheus,
        ...
      }:
      let
        podLabels = scope.selectorLabels // {
          tier = "api";
        };
      in
      {
        deployment = scope.mkDeployment {
          name = "api";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = podLabels;
              spec.containers = [
                (
                  {
                    name = "api";
                    image = "example/api:1";
                    ports = [ { containerPort = 8081; } ];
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
          name = "api";
          labels = scope.selectorLabels;
          spec = {
            selector = scope.selectorLabels;
            ports = [ { port = 8081; } ];
          };
        };
        serviceMonitor = prometheus.out.mkServiceMonitor scope {
          name = "api";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            endpoints = [ { targetPort = 8081; } ];
          };
        };
        peers = specPolicy scope {
          name = "api-peers";
          spec = {
            inherit endpointSelector;
            ingress = [ { fromEndpoints = [ { matchLabels = podLabels; } ]; } ];
          };
        };
        root = {
          resource = self.deployment;
          requires = [
            self.service
            self.serviceMonitor
            self.peers
          ];
        };
      };
  };

  # Two Deployments behind one Service declare the container port `metrics`
  # with different numbers, and the Service's targetPort is that name.
  twoNumbers = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        prometheus,
        ...
      }:
      let
        deployment =
          name: containerPort:
          let
            podLabels = scope.selectorLabels // {
              role = name;
            };
          in
          scope.mkDeployment {
            inherit name;
            spec = {
              selector.matchLabels = podLabels;
              template = {
                metadata.labels = podLabels;
                spec.containers = [
                  (
                    {
                      name = "app";
                      image = "example/app:1";
                      ports = [
                        {
                          name = "metrics";
                          inherit containerPort;
                        }
                      ];
                    }
                    // containerBase
                  )
                ];
              };
            };
          };
      in
      {
        first = deployment "amb-a" 8080;
        second = deployment "amb-b" 9090;
        service = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "amb";
          labels = scope.selectorLabels;
          spec = {
            selector = scope.selectorLabels;
            ports = [
              {
                name = "metrics";
                port = 80;
                targetPort = "metrics";
              }
            ];
          };
        };
        serviceMonitor = prometheus.out.mkServiceMonitor scope {
          name = "amb";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            endpoints = [ { port = "metrics"; } ];
          };
        };
        root = {
          resource = self.service;
          requires = [
            self.first
            self.second
            self.serviceMonitor
          ];
        };
      };
  };

  # A host-network DaemonSet whose ServiceMonitor endpoint names a target
  # port no container declares, so the scrape port has no number.
  hostExporter = {
    meta = {
      version = "test";
    };
    build =
      {
        self,
        scope,
        prometheus,
        ...
      }:
      {
        daemonSet = scope.mkDaemonSet {
          name = "hostexp";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec = {
                hostNetwork = true;
                containers = [
                  (
                    {
                      name = "exp";
                      image = "example/exp:1";
                      ports = [ { containerPort = 9999; } ];
                    }
                    // containerBase
                  )
                ];
              };
            };
          };
        };
        service = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "hostexp";
          labels = scope.selectorLabels;
          spec = {
            selector = scope.selectorLabels;
            ports = [
              {
                name = "web";
                port = 9999;
              }
            ];
          };
        };
        serviceMonitor = prometheus.out.mkServiceMonitor scope {
          name = "hostexp";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            endpoints = [ { targetPort = "metrics"; } ];
          };
        };
        root = {
          resource = self.daemonSet;
          requires = [
            self.service
            self.serviceMonitor
          ];
        };
      };
  };

  # A remote-write receiver and a Prometheus CR that writes to it.
  receiver = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        deployment = scope.mkDeployment {
          name = "receiver";
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec.containers = [
                (
                  {
                    name = "receiver";
                    image = "example/receiver:1";
                    ports = [ { containerPort = 9201; } ];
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
          name = "receiver";
          spec = {
            selector = scope.selectorLabels;
            ports = [ { port = 9201; } ];
          };
        };
        root = {
          resource = self.service;
          requires = [ self.deployment ];
        };
      };
  };
  remoteWriter = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        prometheus,
        receiver,
        ...
      }:
      {
        writer = scope.mkCR prometheus.out.crds.Prometheus {
          name = "writer";
          spec.remoteWrite = [ { url = "http://${receiver.out.fqdn}:9201/api/v1/write"; } ];
        };
        root = self.writer;
      };
  };

  clusterWith =
    {
      server ? { },
      extra ? { },
    }:
    mkCluster [
      { instances.dns = baseInstances.instances.dns; }
      netpolOn
      {
        instances.monitoring = {
          prometheus-operator.package = pkg "prometheus-operator";
          prometheus-server = {
            package = pkg "prometheus";
            config = server;
          };
          node-exporter = {
            package = pkg "node-exporter";
            approve = {
              hostNetwork = true;
              hostPID = true;
              hostPath = [ "/" ];
            };
          };
        };
        instances.apps.scraped.package = scraped;
      }
      extra
    ];

  matchExpressionsPods = {
    instances.watch.expr.package = podMonitorOnly "expr" {
      selector.matchExpressions = [
        {
          key = "app";
          operator = "In";
          values = [ "expr" ];
        }
      ];
      podMetricsEndpoints = [ { portNumber = 9090; } ];
    };
  };

  unnamedServer = {
    cluster.factBehavior."monitoring.coreos.com/Prometheus".endpoint = "conduct";
  };

  noDefaultDeny = {
    networkPolicy.defaultDeny = false;
  };

  # PodMonitor `watch/named` over pods an operator would create, scraped on
  # a port name that no Kix container declares.
  namedPortPods = {
    instances.watch.named.package = podMonitorOnly "named" {
      selector.matchLabels.app = "named";
      podMetricsEndpoints = [ { port = "pgexporter"; } ];
    };
  };

  scrapeLib = import ../../plugins/netpol/scrape.nix { inherit lib; };

  # Runs `scrape.derive` under default deny over the cluster's resources and
  # reports its errors as warnings prefixed "scrape error: ".
  errorProbe.hooks.clusterProcessors.scrape-error-probe = ctx: {
    warnings =
      map (e: "scrape error: ${e}")
        (scrapeLib.derive {
          inherit (ctx.emit) mkResource;
          inherit (ctx) resources nsResources realNsNames;
          enforcerApi = (ctx.cluster.findRoleProvider "network-policy-enforcer").out.netpol;
          enforced = {
            ingress = true;
            egress = true;
          };
          defaultDeny = true;
        }).errors;
  };

  # Runs `scrape.derive` over the cluster's resources with a
  # `matchExpressions` term added to Deployment apps/main's selector, and
  # reports the selectors of the derived policies for target svc-server as
  # a warning "scrape selectors: <json>". Kix's workload builders keep only
  # `matchLabels`, so a selector with `matchExpressions` reaches the
  # derivation only from a rendered chart.
  expressionsProbe.hooks.clusterProcessors.scrape-expressions-probe =
    ctx:
    let
      withExpressions =
        r:
        if (r.kind or "") == "Deployment" && r.rawManifest.metadata.name == "main" then
          r
          // {
            rawManifest = lib.recursiveUpdate r.rawManifest {
              spec.selector.matchExpressions = [
                {
                  key = "role";
                  operator = "Exists";
                }
              ];
            };
          }
        else
          r;
      derived = scrapeLib.derive {
        inherit (ctx.emit) mkResource;
        inherit (ctx) nsResources realNsNames;
        resources = map withExpressions ctx.resources;
        enforcerApi = (ctx.cluster.findRoleProvider "network-policy-enforcer").out.netpol;
        enforced = {
          ingress = true;
          egress = true;
        };
        defaultDeny = true;
      };
      ingress = lib.findFirst (
        p: lib.hasPrefix "monitoring-prometheus-server-scrape-svc-server" p.rawManifest.metadata.name
      ) null derived.ingressPolicies;
      egress = lib.findFirst (r: (r.selector."app.kubernetes.io/instance" or null) == "labelled") null (
        builtins.concatMap (p: p.rawManifest.spec.egress or [ ]) derived.egressPolicies
      );
    in
    {
      warnings = [
        "scrape selectors: ${
          builtins.toJSON {
            ingress = ingress.rawManifest.spec.endpointSelector.matchLabels;
            egress = egress.selector;
          }
        }"
      ];
    };

  # True when `extra` fails evaluation under default deny and the scrape
  # derivation reports an error containing `infix` for it. The errors are
  # read from a cluster without default deny, which evaluates.
  failsUnderDefaultDeny =
    infix: extra:
    let
      probed = clusterWith {
        extra.imports = [
          extra
          noDefaultDeny
          errorProbe
        ];
      };
      errors = map (lib.removePrefix "scrape error: ") (
        builtins.filter (lib.hasPrefix "scrape error: ") (warningsOf probed)
      );
    in
    (
      evalFails (clusterWith {
        inherit extra;
      })
      && builtins.any (lib.hasInfix infix) errors
    )
    || throw "expected a default-deny scrape error containing '${infix}'; errors: ${show errors}";

  cnpsOf = cluster: ofKind "CiliumNetworkPolicy" (manifests cluster);
  # Target ingress policies end in a hash of the server and the target.
  byPrefix =
    prefix: ms:
    lib.findFirst (m: builtins.match "${prefix}-[0-9a-f]{8}" m.metadata.name != null) null ms;
  allByPrefix =
    prefix: ms: builtins.filter (m: builtins.match "${prefix}-[0-9a-f]{8}" m.metadata.name != null) ms;
  warningsOf = cluster: map (w: w.message) cluster.diagnostics.warnings;
  hasWarning = infix: cluster: builtins.any (lib.hasInfix infix) (warningsOf cluster);
  scrapeEgress = cluster: byName "prometheus-server-scrape-egress" (cnpsOf cluster);
  egressRules = cluster: (scrapeEgress cluster).spec.egress;
  rulesOf = kind: rules: builtins.filter (r: r.stubRule == kind) rules;
  # Service egress rules by the target's pod selector `app.kubernetes.io/name`
  # or `app`.
  serviceRuleFor =
    cluster: label: value:
    lib.findFirst (r: (r.selector.${label} or null) == value) null (
      rulesOf "service-egress" (egressRules cluster)
    );
  webName = "scraped";

  serverSelector = {
    "app.kubernetes.io/name" = "prometheus";
    "operator.prometheus.io/name" = "prometheus-server";
  };

  show = builtins.toJSON;
in
{
  prometheus-scrape-server-egress-has-dns-and-apiserver =
    let
      p = byName "prometheus-server-server-egress" (cnpsOf (clusterWith { }));
    in
    (
      p != null
      && p.metadata.namespace == "monitoring"
      && p.spec.endpointSelector.matchLabels == serverSelector
      &&
        map (r: r.stubRule) p.spec.egress == [
          "dns-egress"
          "apiserver-egress"
        ]
    )
    || throw "server egress: ${show p}";

  prometheus-scrape-egress-reaches-named-port-as-number =
    let
      cluster = clusterWith { };
      p = scrapeEgress cluster;
      rule = serviceRuleFor cluster "app.kubernetes.io/name" webName;
    in
    (
      p.metadata.namespace == "monitoring"
      && p.spec.endpointSelector.matchLabels == serverSelector
      && rule.namespace == "apps"
      &&
        rule.ports == [
          {
            port = "8080";
            protocol = "TCP";
          }
        ]
    )
    || throw "web egress rule: ${show rule}; policy: ${show p}";

  prometheus-scrape-target-ingress-admits-the-server =
    let
      p = byPrefix "monitoring-prometheus-server-scrape-svc-web" (cnpsOf (clusterWith { }));
      rule = builtins.head p.spec.ingress;
    in
    (
      p.metadata.namespace == "apps"
      && rule.stubRule == "caller-ingress"
      && rule.callerSelector == serverSelector
      && rule.callerNamespace == "monitoring"
      &&
        rule.ports == [
          {
            port = "8080";
            protocol = "TCP";
          }
        ]
    )
    || throw "web ingress: ${show p}";

  # A target whose selector adds a label to its one workload's selector:
  # the scrape policies select by the workload's selector, which every pod
  # of it matches, so pods a roll has not yet given the label stay
  # scrapeable. That holds through a ServiceMonitor and a PodMonitor. The
  # target's own selector stays when it is the workload's, when it lacks
  # one of the workload's labels (a target with another value for one of
  # them selects none of that workload's pods, so it is not backed by it),
  # when the
  # workload's selector has `matchExpressions`, when two workloads with
  # different selectors back it, and when the workload's selector also
  # matches a sibling's pods. Without default deny, the wider selector
  # would put the scrape ingress policy on `worker`, which nothing else
  # isolates, and cut it off from every other caller.
  prometheus-scrape-selects-by-the-workload-selector =
    let
      selectorsWith =
        extra: args:
        let
          cnps = cnpsOf (clusterWith {
            extra = extra // {
              instances.apps.labelled.package = labelled args;
            };
          });
          prefix =
            if args.podMonitor or false then
              "monitoring-prometheus-server-scrape-pods-server"
            else
              "monitoring-prometheus-server-scrape-svc-server";
          ingress = byPrefix prefix cnps;
          egress = lib.findFirst (r: (r.selector."app.kubernetes.io/instance" or null) == "labelled") null (
            rulesOf "service-egress" (byName "prometheus-server-scrape-egress" cnps).spec.egress
          );
        in
        {
          ingress = if ingress == null then null else ingress.spec.endpointSelector.matchLabels;
          egress = if egress == null then null else egress.selector;
        };
      selectors = selectorsWith { };
      instance = {
        "app.kubernetes.io/instance" = "labelled";
        "app.kubernetes.io/name" = "labelled";
      };
      wide = {
        ingress = instance;
        egress = instance;
      };
      kept = sel: {
        ingress = sel;
        egress = sel;
      };
      server = instance // {
        role = "server";
      };
      cases = {
        narrowed = selectors { } == wide;
        podMonitor = selectors { podMonitor = true; } == wide;
        same = selectors { target = i: i; } == wide;
        missingKey =
          selectors {
            target = i: removeAttrs i [ "app.kubernetes.io/name" ] // { role = "server"; };
          } == kept {
            "app.kubernetes.io/instance" = "labelled";
            role = "server";
          };
        expressions =
          let
            probed = clusterWith {
              extra = {
                imports = [ expressionsProbe ];
                instances.apps.labelled.package = labelled { };
              };
            };
            reported = map (lib.removePrefix "scrape selectors: ") (
              builtins.filter (lib.hasPrefix "scrape selectors: ") (warningsOf probed)
            );
          in
          map builtins.fromJSON reported == [ (kept server) ];
        twoWorkloads = selectors { twoWorkloads = true; } == kept server;
        sibling = selectorsWith noDefaultDeny { sibling = true; } == kept server;
      };
    in
    builtins.all (x: x) (builtins.attrValues cases) || throw "scrape selectors: ${show cases}";

  # The PodMonitor's pods are not Kix workloads, so the port name stays a
  # name. Without default deny the target gets no egress rule (a rule
  # without ports would admit every port) and a warning.
  prometheus-scrape-unresolved-port-name-gets-no-egress =
    let
      cluster = clusterWith {
        extra = noDefaultDeny // namedPortPods;
      };
    in
    (
      serviceRuleFor cluster "app" "named" == null
      && serviceRuleFor cluster "app" "operand" != null
      && hasWarning "target watch/pods-named has port pgexporter, a name no Kix container declares" cluster
    )
    || throw "named port: rules ${show (egressRules cluster)}; warnings ${show (warningsOf cluster)}";

  # Under default deny the same target fails evaluation.
  prometheus-scrape-unresolved-port-name-fails-under-default-deny = failsUnderDefaultDeny "target watch/pods-named has port pgexporter, a name no Kix container declares" namedPortPods;

  # The target ingress rule keeps the name, which the receiving pod
  # resolves.
  prometheus-scrape-unresolved-port-name-ingress-keeps-name =
    let
      ingress = byPrefix "monitoring-prometheus-server-scrape-pods-named" (
        cnpsOf (clusterWith {
          extra = namedPortPods // {
            networkPolicy.directions = "ingress";
          };
        })
      );
    in
    (builtins.head ingress.spec.ingress).ports == [
      {
        port = "pgexporter";
        protocol = "TCP";
      }
    ]
    || throw "named port ingress: ${show ingress}";

  # node-exporter runs on the host network: a host rule on its port and no
  # ingress policy.
  prometheus-scrape-host-network-target =
    let
      cluster = clusterWith { };
      hostRules = rulesOf "host-network-egress" (egressRules cluster);
      names = map (m: m.metadata.name) (cnpsOf cluster);
    in
    (
      hostRules == [
        {
          stubRule = "host-network-egress";
          ports = [
            {
              port = "9100";
              protocol = "TCP";
            }
          ];
        }
      ]
      && !(builtins.any (lib.hasInfix "scrape-svc-node-exporter") names)
    )
    || throw "host rules: ${show hostRules}; names: ${show names}";

  # The kubelets and the control plane run on the nodes' network, in pods
  # Kix does not build: a host rule on each port, and no policy that selects
  # those pods. CoreDNS runs on the pod network. A component with fixed
  # addresses gets a rule for them, with the port its Endpoints object names,
  # and a subset with no address that is ready gets none.
  prometheus-scrape-components-on-nodes =
    let
      cluster =
        monitors:
        clusterWith {
          extra.instances = {
            monitoring.default-rules = {
              package = pkg "prometheus-default-rules";
              config = { inherit monitors; };
            };
            # The bridge Services live in kube-system, which an instance
            # there declares.
            kube-system.placeholder = {
              package = pkg "secret";
              config.stringData.unused = "test-only";
            };
          };
        };
      portsOf = kind: c: lib.sort (a: b: a < b) (map portOf (rulesOf kind (egressRules c)));
      portOf = r: lib.toInt (toString (builtins.head r.ports).port);
      names = c: map (m: m.metadata.name) (cnpsOf c);
      onNodes = cluster { };
      byHand = clusterWith { extra.instances.outside.outside.package = handwrittenEndpoints; };
      portName = {
        instances.apps.named.package = {
          meta.version = "test";
          build =
            {
              self,
              scope,
              kix,
              prometheus,
              ...
            }:
            {
              monitor = prometheus.out.mkServiceMonitor scope {
                name = "named";
                annotations.${kix.keys.scrapesNodePort} = "https-metrics";
                spec = {
                  selector.matchLabels.app = "named";
                  endpoints = [ { port = "https-metrics"; } ];
                };
              };
              root = self.monitor;
            };
        };
      };
      # A proxy for etcd's metrics on the pod network, which Kix builds.
      proxied = clusterWith {
        extra.instances = {
          monitoring.default-rules = {
            package = pkg "prometheus-default-rules";
            config.monitors.etcd = {
              port = 8080;
              selector = {
                "app.kubernetes.io/instance" = "etcd-proxy";
                "app.kubernetes.io/name" = "etcd-proxy";
              };
            };
          };
          kube-system.etcd-proxy.package = scraped;
        };
      };
      fixed = cluster {
        etcd = {
          endpoints = [
            "10.0.0.10"
            "fd00::10"
          ];
          port = 2382;
        };
        kubelet.enabled = false;
        kubeProxy.port = 10299;
      };
    in
    (
      portsOf "host-network-egress" onNodes == [
        2381
        9100
        10249
        10250
        10257
        10259
      ]
      && rulesOf "address-egress" (egressRules onNodes) == [ ]
      && (serviceRuleFor onNodes "k8s-app" "kube-dns").namespace == "kube-system"
      && !(builtins.any (lib.hasInfix "kube-scheduler") (names onNodes))
      && builtins.any (lib.hasInfix "scrape-svc-default-rules-coredns") (names onNodes)
      &&
        portsOf "host-network-egress" fixed == [
          9100
          10257
          10259
          10299
        ]
      &&
        map (r: r.cidrs) (rulesOf "address-egress" (egressRules fixed)) == [
          [
            "10.0.0.10/32"
            "fd00::10/128"
          ]
        ]
      && portsOf "address-egress" fixed == [ 2382 ]
      && !(builtins.any (lib.hasInfix "kube-etcd") (names fixed))
      && (serviceRuleFor proxied "app.kubernetes.io/name" "etcd-proxy").namespace == "kube-system"
      && !(builtins.elem 8080 (portsOf "host-network-egress" proxied))
      && failsUnderDefaultDeny "its port https-metrics is a name" portName
      && portsOf "address-egress" byHand == [ 9400 ]
      && portsOf "host-network-egress" byHand == [ 9100 ]
    )
    || throw "proxied: ${show (egressRules proxied)}; by hand: ${show (egressRules byHand)}; components on nodes: ${show (egressRules onNodes)}; fixed: ${show (egressRules fixed)}; names: ${show (names onNodes)}";

  # A serviceMonitorSelector that the web monitor's labels do not satisfy
  # leaves it out; node-exporter's monitor carries no `team` label either.
  prometheus-scrape-honours-monitor-selector =
    let
      cluster = clusterWith { server.extraSpec.serviceMonitorSelector.matchLabels.team = "platform"; };
      names = map (m: m.metadata.name) (cnpsOf cluster);
    in
    (
      serviceRuleFor cluster "app.kubernetes.io/name" webName == null
      && !(builtins.any (lib.hasPrefix "monitoring-prometheus-server-scrape-svc-web") names)
      && rulesOf "host-network-egress" (egressRules cluster) == [ ]
      && serviceRuleFor cluster "app" "operand" != null
    )
    || throw "selector not honoured: ${show (egressRules cluster)}";

  # A null namespace selector means the Prometheus's own namespace, so the
  # PodMonitor in `apps` is not selected.
  prometheus-scrape-null-namespace-selector-is-own-namespace =
    let
      cluster = clusterWith { server.extraSpec.podMonitorNamespaceSelector = null; };
    in
    (
      serviceRuleFor cluster "app" "operand" == null
      && serviceRuleFor cluster "app.kubernetes.io/name" webName != null
    )
    || throw "podMonitorNamespaceSelector null: ${show (egressRules cluster)}";

  prometheus-scrape-egress-only-direction =
    let
      cluster = clusterWith { extra.networkPolicy.directions = "egress"; };
      names = map (m: m.metadata.name) (cnpsOf cluster);
    in
    (scrapeEgress cluster != null && !(builtins.any (lib.hasInfix "-scrape-svc-") names))
    || throw "egress-only: ${show names}";

  prometheus-scrape-alertmanager-target =
    let
      # The prometheus package names the Alertmanager it binds in
      # spec.alerting.
      cluster = clusterWith {
        extra.instances.monitoring.alertmanager.package = pkg "alertmanager";
      };
      ingress = byPrefix "monitoring-prometheus-server-scrape-svc-alertmanager" (cnpsOf cluster);
    in
    (
      ingress != null
      &&
        (builtins.head ingress.spec.ingress).ports == [
          {
            port = "9093";
            protocol = "TCP";
          }
          # The operator's config-reloader sidecar.
          {
            port = "8080";
            protocol = "TCP";
          }
        ]
    )
    || throw "alertmanager ingress: ${show ingress}";

  # Without enforced egress, neither the server's operand policy nor the
  # scrape egress exists, so the server pods keep open egress. Target
  # ingress is still emitted, including the server's own for its
  # self-scrape.
  prometheus-scrape-ingress-only-direction =
    let
      cluster = clusterWith { extra.networkPolicy.directions = "ingress"; };
      cnps = cnpsOf cluster;
      names = map (m: m.metadata.name) cnps;
      serverPolicies = builtins.filter (
        p: (p.spec.endpointSelector.matchLabels or null) == serverSelector && p.spec ? egress
      ) cnps;
    in
    (
      serverPolicies == [ ]
      && !(builtins.elem "prometheus-server-server-egress" names)
      && byPrefix "monitoring-prometheus-server-scrape-svc-web" cnps != null
    )
    || throw "ingress-only: server policies ${show serverPolicies}; names ${show names}";

  # Without default deny, a target gets scrape ingress only when another
  # ingress policy already isolates its pods. The web Deployment has none,
  # and the operand pods have one only when operand-peers is present.
  prometheus-scrape-no-default-deny-only-isolated-targets =
    let
      withoutPeers = cnpsOf (clusterWith {
        extra.networkPolicy.defaultDeny = false;
      });
      withPeers = cnpsOf (clusterWith {
        extra = {
          networkPolicy.defaultDeny = false;
          instances.apps.operand-peers.package = operandPeers;
        };
      });
      web = byPrefix "monitoring-prometheus-server-scrape-svc-web";
      operand = byPrefix "monitoring-prometheus-server-scrape-pods-operand";
    in
    (
      web withoutPeers == null
      && operand withoutPeers == null
      && web withPeers == null
      && operand withPeers != null
      && byName "prometheus-server-scrape-egress" withoutPeers != null
    )
    || throw "defaultDeny = false: ${show (map (m: m.metadata.name) withPeers)}";

  # A target in a namespace without its own default deny (here a platform
  # namespace) is treated as default deny off: it gets scrape ingress only
  # when another policy already isolates its pods.
  prometheus-scrape-platform-namespace-only-isolated-targets =
    let
      withoutPeers = cnpsOf (clusterWith {
        extra.networkPolicy.platformNamespaces = [ "apps" ];
      });
      withPeers = cnpsOf (clusterWith {
        extra = {
          networkPolicy.platformNamespaces = [ "apps" ];
          instances.apps.operand-peers.package = operandPeers;
        };
      });
      web = byPrefix "monitoring-prometheus-server-scrape-svc-web";
      operand = byPrefix "monitoring-prometheus-server-scrape-pods-operand";
    in
    (
      web withoutPeers == null
      && operand withoutPeers == null
      && web withPeers == null
      && operand withPeers != null
      && byName "apps-default-deny" withoutPeers == null
      && byName "monitoring-default-deny" withoutPeers != null
    )
    || throw "platform namespace: ${show (map (m: m.metadata.name) withPeers)}";

  # Without default deny, isolation is read from the labels of the pods
  # behind the target, not from the Service selector. A policy selecting
  # `tier=api`, which only the pods carry, isolates them, so the target gets
  # scrape ingress; a policy selecting pods without `tier` matches the
  # Service selector but not the pods, so the target gets none.
  prometheus-scrape-isolation-reads-pod-labels =
    let
      apiIngress =
        endpointSelector:
        byPrefix "monitoring-prometheus-server-scrape-svc-api" (
          cnpsOf (clusterWith {
            extra = noDefaultDeny // {
              instances.apps.tiered.package = tiered endpointSelector;
            };
          })
        );
      byExtraLabel = apiIngress { matchLabels.tier = "api"; };
      byMissingLabel = apiIngress {
        matchExpressions = [
          {
            key = "tier";
            operator = "DoesNotExist";
          }
        ];
      };
    in
    (byExtraLabel != null && byMissingLabel == null)
    || throw "isolation: by extra label ${show byExtraLabel}; by missing label ${show byMissingLabel}";

  # Pods Kix did not build are known by the target selector alone. A policy
  # the selector implies isolates all of them, including one with NotIn on
  # a key the selector fixes. A policy with DoesNotExist on a key outside the
  # selector may isolate only some, so the target gets no scrape ingress and
  # a warning.
  prometheus-scrape-isolation-of-unknown-pods =
    let
      clusterOn =
        endpointSelector:
        clusterWith {
          extra = noDefaultDeny // {
            instances.apps.operand-peers.package = operandPeersOn endpointSelector;
          };
        };
      operandIngress =
        cluster: byPrefix "monitoring-prometheus-server-scrape-pods-operand" (cnpsOf cluster);
      byNotIn = clusterOn {
        matchExpressions = [
          {
            key = "app";
            operator = "NotIn";
            values = [ "other" ];
          }
        ];
      };
      byDoesNotExist = clusterOn {
        matchLabels.app = "operand";
        matchExpressions = [
          {
            key = "role";
            operator = "DoesNotExist";
          }
        ];
      };
    in
    (
      operandIngress byNotIn != null
      && operandIngress byDoesNotExist == null
      && hasWarning "scrapes target apps/pods-operand. Another ingress policy may isolate only some of the target's pods" byDoesNotExist
      && builtins.any (
        w:
        lib.hasInfix "Another ingress policy" w.message
        && (w.object.kind or null) == "Prometheus"
        && (w.object.namespace or null) == "monitoring"
        && (w.instance or null) != null
      ) byDoesNotExist.diagnostics.warnings
    )
    || throw "unknown pods: NotIn ${show (operandIngress byNotIn)}; DoesNotExist ${show (operandIngress byDoesNotExist)}, warnings ${show (warningsOf byDoesNotExist)}";

  # A Kubernetes NetworkPolicy from `namespaces.<ns>.networkPolicies`
  # isolates ingress when its policyTypes include Ingress or are absent, with
  # or without an `ingress` key. One with only Egress does not.
  prometheus-scrape-isolation-reads-kubernetes-network-policies =
    let
      webIngress =
        policy:
        byPrefix "monitoring-prometheus-server-scrape-svc-web" (
          cnpsOf (clusterWith {
            extra = noDefaultDeny // {
              namespaces.apps.networkPolicies.lockdown = policy;
            };
          })
        );
      noTypes = webIngress { podSelector = { }; };
      ingressType = webIngress {
        podSelector = { };
        policyTypes = [ "Ingress" ];
      };
      egressType = webIngress {
        podSelector = { };
        policyTypes = [ "Egress" ];
      };
    in
    (noTypes != null && ingressType != null && egressType == null)
    || throw "NetworkPolicy isolation: no types ${show noTypes}; Ingress ${show ingressType}; Egress ${show egressType}";

  # A port name the Kix workloads behind a Service declare with two numbers
  # resolves to both, on the egress and the ingress rule.
  prometheus-scrape-port-name-with-two-numbers =
    let
      cluster = clusterWith { extra.instances.apps.amb.package = twoNumbers; };
      sortPorts = ports: lib.sort (a: b: a.port < b.port) ports;
      expected = [
        {
          port = "8080";
          protocol = "TCP";
        }
        {
          port = "9090";
          protocol = "TCP";
        }
      ];
      egress = serviceRuleFor cluster "app.kubernetes.io/name" "amb";
      ingress = byPrefix "monitoring-prometheus-server-scrape-svc-amb" (cnpsOf cluster);
    in
    (
      sortPorts egress.ports == expected
      && sortPorts (builtins.head ingress.spec.ingress).ports == expected
    )
    || throw "two numbers: egress ${show egress}; ingress ${show ingress}";

  # `namespaceSelector.any` covers every Kix namespace: the monitor's own,
  # which has no workload, and one that holds only custom resources.
  prometheus-scrape-any-namespace =
    let
      cnps = cnpsOf (clusterWith {
        extra.instances = {
          watch.listeners.package = podMonitorOnly "listeners" {
            namespaceSelector.any = true;
            selector.matchLabels.app = "listener";
            podMetricsEndpoints = [ { portNumber = 8080; } ];
          };
          runners.cr.package = crOnly;
        };
      });
      namespaces = map (p: p.metadata.namespace) (
        allByPrefix "monitoring-prometheus-server-scrape-pods-listeners" cnps
      );
    in
    (
      builtins.elem "watch" namespaces
      && builtins.elem "runners" namespaces
      && builtins.elem "apps" namespaces
    )
    || throw "any: ingress namespaces ${show namespaces}";

  # Prometheus `c` in `a-b` and `b-c` in `a` join to the same readable name;
  # each gets its own target ingress.
  prometheus-scrape-two-servers =
    let
      cnps = cnpsOf (clusterWith {
        extra.instances = {
          "a-b".c.package = pkg "prometheus";
          a."b-c".package = pkg "prometheus";
        };
      });
      operand = allByPrefix "a-b-c-scrape-pods-operand" cnps;
      callers = lib.sort (x: y: x < y) (map (p: (builtins.head p.spec.ingress).callerNamespace) operand);
    in
    (
      callers == [
        "a"
        "a-b"
      ]
      && builtins.all (p: p.metadata.namespace == "apps") operand
    )
    || throw "two servers: ${show (map (p: p.metadata.name) operand)}";

  prometheus-scrape-warns-on-match-expressions =
    let
      cluster = clusterWith {
        extra = noDefaultDeny // matchExpressionsPods;
      };
    in
    (
      hasWarning "PodMonitor watch/expr: its selector uses matchExpressions" cluster
      && !(builtins.any (lib.hasInfix "scrape-pods-expr") (map (m: m.metadata.name) (cnpsOf cluster)))
    )
    || throw "matchExpressions warning: ${show (warningsOf cluster)}";

  prometheus-scrape-match-expressions-fails-under-default-deny = failsUnderDefaultDeny "PodMonitor watch/expr: its selector uses matchExpressions" matchExpressionsPods;

  # A host rule without ports would open every node port, so the target
  # gets none and a warning instead.
  prometheus-scrape-host-network-without-port-number =
    let
      cluster = clusterWith {
        extra = noDefaultDeny // {
          instances.apps.hostexp.package = hostExporter;
          instances.apps.hostexp.approve.hostNetwork = true;
        };
      };
      hostRules = rulesOf "host-network-egress" (egressRules cluster);
    in
    (
      builtins.all (r: r.ports != [ ]) hostRules
      && hasWarning "target apps/svc-hostexp runs on the host network" cluster
    )
    || throw "portless host target: rules ${show hostRules}; warnings ${show (warningsOf cluster)}";

  prometheus-scrape-host-network-without-port-number-fails-under-default-deny =
    failsUnderDefaultDeny "target apps/svc-hostexp runs on the host network"
      {
        instances.apps.hostexp.package = hostExporter;
        instances.apps.hostexp.approve.hostNetwork = true;
      };

  # A Prometheus CRD without a podSelector (here through the cluster
  # override) gives no scrape policy and a warning.
  prometheus-scrape-warns-without-pod-selector =
    let
      cluster = clusterWith {
        extra = noDefaultDeny // unnamedServer;
      };
    in
    (
      scrapeEgress cluster == null
      && hasWarning "Prometheus monitoring/prometheus-server: the Prometheus CRD declares no factBehavior.podSelector" cluster
    )
    || throw "no podSelector: ${show (warningsOf cluster)}";

  prometheus-scrape-without-pod-selector-fails-under-default-deny = failsUnderDefaultDeny "Prometheus monitoring/prometheus-server: the Prometheus CRD declares no factBehavior.podSelector" unnamedServer;

  # The CRD's `endpoint = "terminate"` gives a remote-write URL built from a
  # dependency's address an operand egress from the server pods and an
  # ingress at the receiver.
  prometheus-scrape-remote-write-operand-egress =
    let
      cnps = cnpsOf (clusterWith {
        extra =
          { ref, ... }:
          {
            instances.sink.receiver.package = receiver;
            instances.monitoring.writer = {
              package = remoteWriter;
              deps.receiver = ref.sink.receiver;
            };
          };
      });
      crOperand = builtins.filter (
        p: (p.metadata.labels.${kixKeys.policyType} or null) == "cr-operand"
      ) cnps;
      egress = lib.findFirst (p: p.metadata.name == "writer-prometheus-writer-egress") null crOperand;
      ingress = lib.findFirst (
        p:
        p.metadata.namespace == "sink"
        && lib.hasPrefix "monitoring-writer-prometheus-writer-to-" p.metadata.name
      ) null cnps;
      serviceRule = lib.findFirst (r: r.stubRule == "service-egress") null egress.spec.egress;
    in
    (
      egress != null
      &&
        egress.spec.endpointSelector.matchLabels == {
          "app.kubernetes.io/name" = "prometheus";
          "operator.prometheus.io/name" = "writer";
        }
      && serviceRule.namespace == "sink"
      && ingress != null
      && (builtins.head ingress.spec.ingress).callerNamespace == "monitoring"
    )
    || throw "remote write: ${show (map (p: "${p.metadata.namespace}/${p.metadata.name}") cnps)}";

  prometheus-scrape-netpol-off-emits-nothing =
    let
      cluster = mkCluster [
        { instances.dns = baseInstances.instances.dns; }
        {
          instances.monitoring = {
            prometheus-operator.package = pkg "prometheus-operator";
            prometheus-server.package = pkg "prometheus";
          };
          instances.apps.scraped.package = scraped;
        }
      ];
    in
    cnpsOf cluster == [ ] || throw "netpol off: ${show (map (m: m.metadata.name) (cnpsOf cluster))}";

  # Targets in additionalScrapeConfigs get no policy, and Kix names them in
  # a warning, with or without default deny.
  prometheus-scrape-warns-on-additional-scrape-configs =
    let
      says = hasWarning "Prometheus monitoring/prometheus-server sets spec.additionalScrapeConfigs";
      warned = clusterWith {
        server.extraSpec.additionalScrapeConfigs = {
          name = "extra-scrapes";
          key = "scrapes.yaml";
        };
      };
    in
    (says warned && !(says (clusterWith { })) && scrapeEgress warned != null)
    || throw "additionalScrapeConfigs warnings: ${show (warningsOf warned)}";

  # A Probe the server selects gets no policy for its targets, and Kix
  # names the Probe in a warning.
  prometheus-scrape-warns-on-a-probe =
    let
      probeOnly = {
        meta.version = "test";
        build =
          {
            self,
            scope,
            prometheus,
            ...
          }:
          {
            probe = prometheus.out.mkProbe scope {
              name = "site";
              spec.targets.staticConfig.static = [ "example.com" ];
            };
            root = self.probe;
          };
      };
      warned = clusterWith {
        server.extraSpec = {
          probeSelector = { };
          probeNamespaceSelector = { };
        };
        extra.instances.watch.site.package = probeOnly;
      };
      found = builtins.filter (
        w: lib.hasInfix "selects Probe watch/site, whose targets Kix does not read" w.message
      ) warned.diagnostics.warnings;
    in
    map (w: w.rule) found == [ "library.scrapeTargetsUnread" ]
    || throw "probe warnings: ${show (warningsOf warned)}";
}
