# Tests for the parts of generated network policy that managed clouds need:
# the missing-enforcer error where the platform owns the pod network, and the
# enforcer-neutral arguments of `kix.operandPolicy` (`selector`, `ingress`,
# `egress`, `outside`), the closed list of entity names, the DNS peers the `dns`
# role provider publishes, and which namespaces get a default deny.

{
  lib,
  mkCluster,
  netpolOn,
  manifests,
  byName,
  evalFails,
  containerBase,
  operatorDeployment,
  eval,
  mkCmPackage,
  mkAppPackage,
  baseInstances,
  kixKeys,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };

  # The netpol module loaded so that `kix.fail` returns
  # `{ thrown = <sentences>; }`, which lets a test read the error text.
  netpolModule = helpers.loadCaught ../../plugins/netpol/module.nix;

  # Return the text of the missing-enforcer error for a cluster whose `cni`
  # role has these settings, or null when the check passes.
  missingEnforcerError =
    cniRole:
    let
      m = netpolModule {
        inherit lib;
        config = {
          networkPolicy = {
            enable = true;
            defaultDeny = true;
            enforced = {
              ingress = true;
              egress = true;
            };
            platformIntents = { };
            namespaces = null;
          };
          cluster.roles = lib.optionalAttrs (cniRole != null) { cni = cniRole; };
        };
      };
      # The second entry of the module's `mkMerge` holds the hooks that
      # `networkPolicy.enable` turns on.
      result = (builtins.elemAt m.config.contents 1).content.hooks.clusterProcessors.netpol {
        cluster.findRoleProvider = _: null;
        nsResources = { };
        realNsNames = [ ];
        resources = [ ];
        consumerIngressGrants = [ ];
      };
    in
    (builtins.head result.checks).thrown or null;

  # A package whose `peers` part is `kix.operandPolicy` called with `args`
  # (scope and name added; `args scope` may be a function of `self`), next to a ConfigMap standing in for the custom
  # resource an operator would read, and the operator's Deployment, which
  # the policy names as the creator of the pods.
  operandPackage =
    args:
    { kix, ... }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        {
          cr = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "operand-cr";
          };
          operator = operatorDeployment scope;
          peers = kix.operandPolicy (
            {
              inherit scope;
              name = "operand-peers";
            }
            // (
              let
                given = args scope;
              in
              if builtins.isFunction given then given self else given
            )
          );
          root = {
            resource = self.cr;
            requires = lib.optional (self.peers != null) self.peers;
          };
        };
    };

  # Rules read from the enforcer, so the arguments stay lazy when the scope
  # has none.
  peerRules = scope: {
    operandOf = "apps/Deployment/operator";
    selector.app = "operand";
    ingress = (scope.networkPolicyEnforcer.netpol.mkSelfRules { selector.app = "operand"; }).ingress;
    egress = [ scope.networkPolicyEnforcer.netpol.dnsEgressRule ];
  };

  operandCluster =
    modules: args:
    mkCluster (
      [
        { instances.app.operand.package = operandPackage args; }
      ]
      ++ modules
    );
  operandPolicyIn = cluster: byName "operand-peers" (manifests cluster);

  # A package with one Deployment whose `meta.network` is `network`, and a
  # LoadBalancer Service in front of it when `loadBalancer` is true.
  intentPackage = network: loadBalancer: {
    meta = {
      version = "test";
      inherit network;
    };
    build =
      { self, scope, ... }:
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
                  }
                  // containerBase
                )
              ];
            };
          };
        };
        service =
          if loadBalancer then
            scope.mkResource {
              apiVersion = "v1";
              kind = "Service";
              name = "web";
              spec = {
                type = "LoadBalancer";
                selector = scope.selectorLabels;
                ports = [ { port = 80; } ];
              };
            }
          else
            null;
        root = self.deployment;
      };
  };
  intentCluster =
    network: loadBalancer:
    mkCluster [
      netpolOn
      { instances.app.web.package = intentPackage network loadBalancer; }
    ];
  # A DNS import in kube-system, as a flavour's `platform-dns` declares it,
  # with `dnsPeers` when `peers` is not null.
  dnsImport =
    peers:
    eval.mkImport {
      kind = "Service";
      apiVersion = "v1";
      roles = [ "dns" ];
      out = {
        name = "kube-dns";
        fqdn = "kube-dns.kube-system.svc.cluster.local";
      };
      dnsPeers = peers;
    };

  # Return the DNS rule of the `web` Deployment's egress policy in a cluster
  # whose `dns` role provider is `dnsPackage`.
  webDnsRuleWith =
    dnsPackage:
    let
      cluster = mkCluster [
        netpolOn
        {
          instances.kube-system.platform-dns.package = dnsPackage;
          instances.app.web.package = intentPackage { } false;
        }
      ];
    in
    lib.findFirst (r: (r.stubRule or null) == "dns-egress") null
      (byName "web-deployment-web-egress" (manifests cluster)).spec.egress;

  defaultPeers = [
    {
      namespace = "kube-system";
      podSelector."k8s-app" = "kube-dns";
    }
  ];
  customPeers = [
    {
      namespace = "dns";
      podSelector.app = "resolver";
    }
    { cidr = "169.254.20.10/32"; }
  ];

  cilium = import ../../../packages/experimental/cilium/netpol-rules.nix { inherit lib; };
in
{
  # Where the platform owns the pod network, a `cilium` instance is refused,
  # so the error does not recommend one and names the pod network instead.
  netpol-clouds-missing-enforcer-exclusive-cni =
    let
      exclusive = missingEnforcerError {
        binding = "exclusive";
        provider = "gke-native (dataplane v2)";
      };
      shadowable = missingEnforcerError {
        binding = "shadowable";
        provider = "cilium (environment)";
      };
      unset = missingEnforcerError null;
    in
    (
      exclusive != null
      && !(lib.hasInfix "Declare a `cilium` instance" exclusive)
      && lib.hasInfix "`gke-native (dataplane v2)`" exclusive
      && lib.hasInfix "networkPolicy.enable = false" exclusive
      && lib.hasInfix "Declare a `cilium` instance" shadowable
      && lib.hasInfix "Declare a `cilium` instance" unset
    )
    || throw "missing-enforcer error: exclusive ${toString exclusive}; shadowable ${toString shadowable}; unset ${toString unset}";

  # The standard enforcer and Cilium admit a consumer's namespaces by label.
  netpol-clouds-namespace-ingress-rule =
    let
      args = {
        namespaceLabels."example.com/consumer" = "acme";
        ports = [
          {
            port = 5432;
            targetPort = 5433;
          }
        ];
      };
      standard =
        ((import ../../plugins/netpol/standard.nix { inherit lib; }).mkNetpol {
          platform = {
            provider = "gke";
            ipBlockSelectsPods = false;
            ipBlockSelectsNodes = false;
            ipBlockSeesServiceAddress = false;
            podRangeHoldsOnlyPods = true;
            nodeRangeHoldsOnlyNodes = true;
            podStartsBeforePolicy = false;
          };
          network = { };
        }).mkNamespaceIngressRule
          args;
    in
    (
      standard == {
        from = [ { namespaceSelector.matchLabels."example.com/consumer" = "acme"; } ];
        ports = [
          {
            port = 5433;
            protocol = "TCP";
          }
        ];
      }
      &&
        cilium.mkNamespaceIngressRule args == {
          fromEndpoints = [
            {
              matchLabels."k8s:io.cilium.k8s.namespace.labels.example.com/consumer" = "acme";
              matchExpressions = [
                {
                  key = "k8s:io.kubernetes.pod.namespace";
                  operator = "Exists";
                }
              ];
            }
          ];
          toPorts = [
            {
              ports = [
                {
                  port = "5433";
                  protocol = "TCP";
                }
              ];
            }
          ];
        }
    )
    || throw "namespace ingress rule: standard ${builtins.toJSON standard}, cilium ${builtins.toJSON (cilium.mkNamespaceIngressRule args)}";

  # `selector`, `ingress`, and `egress` render a Cilium spec. Without an
  # enforcer the helper returns null and never reads the rules.
  netpol-clouds-operand-policy-selector =
    let
      off = operandPolicyIn (operandCluster [ ] peerRules);
      on = operandPolicyIn (operandCluster [ netpolOn ] peerRules);
    in
    (
      off == null
      && on.spec.endpointSelector.matchLabels == { app = "operand"; }
      &&
        on.spec.ingress == [
          {
            stubRule = "self-ingress";
            selector.app = "operand";
          }
        ]
      && map (r: r.stubRule) on.spec.egress == [ "dns-egress" ]
    )
    || throw "kix.operandPolicy selector: without enforcer ${builtins.toJSON off}, with enforcer ${builtins.toJSON on}";

  # `outside` opens its ports to every address outside the cluster, after the
  # rules in `egress`. With `networkPolicy.namedHosts` an entry with hosts
  # opens its port to them alone, unless one is an IP address. The enforcer
  # here is a stub that returns each rule as it gets it.
  netpol-clouds-operand-policy-outside =
    let
      rulesOf =
        namedHosts: outside:
        map (r: removeAttrs r [ "stubRule" ]) (
          lib.drop 1
            (operandPolicyIn (
              operandCluster [
                netpolOn
                { networkPolicy = { inherit namedHosts; }; }
              ] (scope: peerRules scope // { inherit outside; })
            )).spec.egress
        );
      warningsOf =
        namedHosts: outside:
        builtins.filter (w: w.rule == "library.hostIsAddress")
          (operandCluster [
            netpolOn
            { networkPolicy = { inherit namedHosts; }; }
          ] (scope: peerRules scope // { inherit outside; })).instances.app.operand._diagnostics.warnings;
      ports = map (port: {
        inherit port;
        protocol = "TCP";
      });
      store = {
        hosts = [
          "s3.example.net"
          "media.s3.example.net."
        ];
        port = 9000;
      };
      address = {
        hosts = [ "10.1.2.3" ];
        port = 5432;
      };
      reached = [
        443
        store
        address
        443
        store
      ];
      got = {
        byPort = rulesOf false reached;
        byHost = rulesOf true reached;
        nothing = rulesOf true [ ];
        # Only the address, and only while the option asks for hosts.
        warned =
          map
            (
              namedHosts:
              map (w: w.rule) (
                warningsOf namedHosts [
                  store
                  address
                ]
              )
            )
            [
              true
              false
            ];
        silent = warningsOf true [ store ];
      };
    in
    got == {
      byPort = [
        {
          to = "world";
          ports = ports [
            443
            9000
            5432
          ];
        }
      ];
      byHost = [
        {
          to = "world";
          ports = ports [
            443
            5432
          ];
        }
        {
          to = "hosts";
          hosts = [
            "s3.example.net"
            "media.s3.example.net"
          ];
          ports = ports [ 9000 ];
        }
      ];
      nothing = [ ];
      warned = [
        [ "library.hostIsAddress" ]
        [ ]
      ];
      silent = [ ];
    }
    || throw "kix.operandPolicy outside: ${builtins.toJSON got}";

  # Rules for a direction the cluster does not enforce are dropped, and a
  # policy left with no rules is null.
  netpol-clouds-operand-policy-selector-directions =
    let
      policyWith =
        directions: args:
        operandPolicyIn (
          operandCluster [
            netpolOn
            { networkPolicy.directions = directions; }
          ] args
        );
      egressOnly = policyWith "egress" peerRules;
      ingressOnly = policyWith "ingress" peerRules;
      dropped = policyWith "egress" (scope: removeAttrs (peerRules scope) [ "egress" ]);
    in
    (
      !(egressOnly.spec ? ingress)
      && egressOnly.spec ? egress
      && ingressOnly.spec ? ingress
      && !(ingressOnly.spec ? egress)
      && dropped == null
    )
    || throw "kix.operandPolicy directions: egress ${builtins.toJSON egressOnly}, ingress ${builtins.toJSON ingressOnly}, dropped ${builtins.toJSON dropped}";

  # A call that passes no `selector` is refused.
  netpol-clouds-operand-policy-selector-refusals =
    let
      neither = operandCluster [ netpolOn ] (scope: removeAttrs (peerRules scope) [ "selector" ]);
      fine = operandCluster [ netpolOn ] peerRules;
    in
    (evalFails neither && !(evalFails fine))
    || throw "kix.operandPolicy refusals: neither ${toString (evalFails neither)}, fine ${toString (evalFails fine)}";

  # A call without `operandOf` is refused with the id of its change record,
  # with or without an enforcer.
  netpol-clouds-operand-policy-needs-operand-of =
    let
      compose = import ../../vocab/operand-policy.nix { inherit lib; };
      refusal = compose.operandPolicy {
        scope = {
          fail = record: record;
          networkPolicyEnforcer = null;
          networkPolicyEnforced = {
            ingress = true;
            egress = true;
          };
        };
        name = "operand-peers";
        selector.app = "operand";
      };
      noArgument = modules: operandCluster modules (scope: removeAttrs (peerRules scope) [ "operandOf" ]);
    in
    (
      refusal.id or null == "K3334"
      && lib.hasInfix "is missing `operandOf`" refusal.message
      && evalFails (noArgument [ ])
      && evalFails (noArgument [ netpolOn ])
      && !(evalFails (operandCluster [ ] peerRules))
    )
    || throw "kix.operandPolicy without operandOf: ${builtins.toJSON refusal}";

  # A resource in another namespace is written in the four-part form, and
  # one in the policy's namespace in the three-part form. A refusal names
  # `caller`, the function the package called.
  netpol-clouds-operand-policy-namespace-form =
    let
      compose = import ../../vocab/operand-policy.nix { inherit lib; };
      scope = {
        fail = record: record;
        namespaceName = "app";
        networkPolicyEnforced = {
          ingress = true;
          egress = true;
        };
        networkPolicyEnforcer.netpol.mkPolicy = { extraArgs, ... }: extraArgs;
        mkResource = null;
      };
      volume = namespace: {
        rawManifest = {
          apiVersion = "cdi.kubevirt.io/v1beta1";
          kind = "DataVolume";
          metadata = {
            name = "disk";
            inherit namespace;
          };
        };
      };
      annotationFor =
        namespace:
        (compose.operandPolicy {
          inherit scope;
          name = "p";
          operandOf = volume namespace;
          selector.app = "x";
          ingress = [ { } ];
        }).annotations.${kixKeys.operandOf};
      refusal = compose.operandPolicy {
        inherit scope;
        name = "p";
        caller = "out.mkClonerPolicy";
        selector.app = "x";
      };
    in
    (
      annotationFor "other" == "cdi.kubevirt.io/DataVolume/other/disk"
      && annotationFor "app" == "cdi.kubevirt.io/DataVolume/disk"
      && lib.hasPrefix "out.mkClonerPolicy \"p\" is missing `operandOf`" refusal.message
    )
    || throw "operandPolicy namespace form: ${annotationFor "other"}, ${annotationFor "app"}, ${builtins.toJSON refusal}";

  # The policy carries the resource's name as `kix.run/operand-of`, written
  # from the resource or from its text form, and no label that marks it as
  # derived. Check 12 refuses a name that is not in the build, and refuses
  # `operandOf = null` when no pod template matches the selector.
  netpol-clouds-operand-policy-names-resource =
    let
      withOperand =
        operandOf: operandCluster [ netpolOn ] (scope: peerRules scope // { inherit operandOf; });
      fromResource = operandPolicyIn (
        operandCluster [ netpolOn ] (scope: self: peerRules scope // { operandOf = self.operator; })
      );
      fromText = operandPolicyIn (withOperand "apps/Deployment/operator");
      absent = withOperand "apps/Deployment/missing";
      unnamed = withOperand null;
      matched = operandCluster [ netpolOn ] (
        scope:
        peerRules scope
        // {
          operandOf = null;
          selector = scope.selectorLabels;
        }
      );
      annotation = p: p.metadata.annotations.${kixKeys.operandOf} or null;
    in
    (
      annotation fromResource == "apps/Deployment/operator"
      && annotation fromText == "apps/Deployment/operator"
      && fromResource.metadata.labels.${kixKeys.policyType} == "operator-managed-workload"
      && evalFails absent
      && evalFails unnamed
      && !(evalFails matched)
      && !((operandPolicyIn matched).metadata.annotations or { } ? ${kixKeys.operandOf})
    )
    || throw "kix.operandPolicy operandOf: ${builtins.toJSON fromResource}; absent fails ${toString (evalFails absent)}; null fails ${toString (evalFails unnamed)}; matched fails ${toString (evalFails matched)}";

  # An intent rule may name only the entities Kix knows, and so may
  # `externalIngressEntities`.
  netpol-clouds-entities-closed-list =
    let
      withEntities = entities: {
        intents.peers.egress = [
          {
            to = "world";
            inherit entities;
          }
        ];
      };
      known = intentCluster (withEntities [
        "host"
        "remote-node"
      ]) false;
      unknownIntent = intentCluster (withEntities [ "health" ]) false;
      knownExternal = intentCluster { externalIngressEntities = [ "all" ]; } true;
      unknownExternal = intentCluster { externalIngressEntities = [ "ingress" ]; } true;
    in
    (
      !(evalFails known)
      && evalFails unknownIntent
      && !(evalFails knownExternal)
      && evalFails unknownExternal
    )
    || throw "entities: known ${toString (evalFails known)}, unknown intent ${toString (evalFails unknownIntent)}, known external ${toString (evalFails knownExternal)}, unknown external ${toString (evalFails unknownExternal)}";

  # A package's `meta.network`, its intents, and their rules may set only
  # the fields Kix reads.
  netpol-clouds-intent-fields-closed-list =
    let
      fails = network: evalFails (intentCluster network false);
      withRule = rule: { intents.peers.egress = [ rule ]; };
      https = [ { port = 443; } ];
    in
    (
      !(fails (withRule {
        to = "world";
        ports = https;
      }))
      && fails (withRule {
        to = "world";
        port = https;
      })
      && fails { intents.peers.egres = [ { to = "world"; } ]; }
      && fails { intent.peers.egress = [ { to = "world"; } ]; }
    )
    || throw "meta.network accepts a field Kix does not read, or refuses one it reads";

  # The enforcer builds every workload's DNS rule from the `dns` provider's
  # `meta.dnsPeers`, and from the kube-dns pods in kube-system when it sets
  # none. A managed provider declares them in its package metadata, and a
  # pod peer without `namespace` is in the provider's namespace.
  netpol-clouds-dns-peers-from-import =
    let
      custom = webDnsRuleWith (dnsImport customPeers);
      unset = webDnsRuleWith (dnsImport null);
      managed = webDnsRuleWith (mkCmPackage {
        name = "dns";
        metaExtra = {
          roles = [ "dns" ];
          dnsPeers = [ { podSelector.app = "resolver"; } ];
        };
        out.fqdn = "dns.kube-system.svc.cluster.local";
      });
    in
    (
      custom.dnsPeers == customPeers
      && unset.dnsPeers == defaultPeers
      &&
        managed.dnsPeers == [
          {
            namespace = "kube-system";
            podSelector.app = "resolver";
          }
        ]
    )
    || throw "DNS peers: custom ${builtins.toJSON custom}, unset ${builtins.toJSON unset}, managed ${builtins.toJSON managed}";

  # A peer must be `{ namespace; podSelector; }` or `{ cidr; }`, and the list
  # must not be empty.
  netpol-clouds-dns-peers-shape =
    let
      fails =
        peers:
        evalFails (mkCluster [
          netpolOn
          {
            instances.kube-system.platform-dns.package = dnsImport peers;
            instances.app.web.package = intentPackage { } false;
          }
        ]);
    in
    (
      fails [ ]
      && fails [ { namespace = "kube-system"; } ]
      && fails [
        {
          cidr = "169.254.20.10/32";
          namespace = "x";
        }
      ]
      && !(fails customPeers)
    )
    || throw "DNS peer shapes";

  # The cilium enforcer writes the kube-dns rule it always wrote for the
  # default peers, one endpoint per pod peer, and refuses a peer given by
  # address, because Cilium refuses a rule that mixes endpoints and CIDRs.
  netpol-clouds-cilium-dns-rule =
    let
      dnsPorts = [
        {
          ports = [
            {
              port = "53";
              protocol = "UDP";
            }
            {
              port = "53";
              protocol = "TCP";
            }
          ];
        }
      ];
      twoPods =
        (cilium.mkRules [
          {
            namespace = "kube-system";
            podSelector."k8s-app" = "node-local-dns";
          }
          {
            namespace = "dns";
            podSelector.app = "resolver";
          }
        ]).dnsEgressRule;
      withCidr = (cilium.mkRules customPeers).dnsEgressRule;
    in
    (
      cilium.dnsEgressRule == {
        toEndpoints = [
          {
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = "kube-system";
              "k8s-app" = "kube-dns";
            };
          }
        ];
        toPorts = dnsPorts;
      }
      &&
        twoPods.toEndpoints == [
          {
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = "kube-system";
              "k8s-app" = "node-local-dns";
            };
          }
          {
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = "dns";
              app = "resolver";
            };
          }
        ]
      && !(builtins.tryEval (builtins.deepSeq withCidr true)).success
    )
    || throw "cilium DNS rule: two pods ${builtins.toJSON twoPods}";

  # A namespace gets `<namespace>-default-deny` when it holds an active
  # instance Kix deploys or the cluster definition declares it, and never
  # when it is in `networkPolicy.platformNamespaces`. A workload Kix deploys
  # in a platform namespace keeps its own policy.
  netpol-clouds-default-deny-namespaces =
    let
      cluster = mkCluster [
        netpolOn
        {
          # Only an import.
          instances.imports.platform-dns.package = dnsImport null;
          # An import, and declared under `namespaces`.
          namespaces.declared = { };
          instances.declared.marker.package = eval.mkImport {
            kind = "Service";
            apiVersion = "v1";
            out.name = "external";
          };
          # Only an optional instance nothing depends on.
          instances.idle.web = {
            package = intentPackage { } false;
            optional = true;
          };
          # A workload Kix deploys.
          instances.app.web.package = intentPackage { } false;
          # A workload Kix deploys in a platform namespace.
          instances.kube-system.web.package = intentPackage { } false;
          networkPolicy.platformNamespaces = [ "kube-system" ];
        }
      ];
      ms = manifests cluster;
      denied = map (m: m.metadata.name) (
        builtins.filter (m: (m.metadata.labels.${kixKeys.policyType} or null) == "default-deny") ms
      );
      want = [
        "app-default-deny"
        "declared-default-deny"
        "infra-default-deny"
      ];
    in
    (
      builtins.sort builtins.lessThan denied == want
      &&
        byName "web-deployment-web-egress" (
          builtins.filter (m: m.metadata.namespace or null == "kube-system") ms
        ) != null
    )
    || throw "default deny in ${builtins.toJSON denied}";

  # Kix writes a caller-ingress policy over a Service's pods only when it
  # deploys them, or when a default deny already isolates them. On a cloud
  # flavour, a workload that dials an import in kube-system (a platform
  # namespace) gets its own egress rule, and no policy selects the
  # platform's pods. A workload that dials a Service Kix deploys gets the
  # policy as before, and so does an import in a namespace with a default
  # deny, because the default deny already isolates its pods.
  netpol-clouds-caller-ingress-only-over-deployed-pods =
    let
      # An import of a Service with a selector, as a platform's.
      platformService =
        name:
        eval.mkImport {
          from = {
            meta.version = "test";
            build =
              { self, scope, ... }:
              {
                service = scope.mkResource {
                  apiVersion = "v1";
                  kind = "Service";
                  inherit name;
                  spec = {
                    selector."k8s-app" = name;
                    ports = [ { port = 443; } ];
                  };
                };
                root = self.service;
              };
          };
        };
      caller = dep: {
        package = mkAppPackage { };
        deps.db = dep;
      };
      cluster = mkCluster [
        (import ../../flavors/gke.nix)
        netpolOn
        # The test enforcer takes the role from the flavour's own.
        { cluster.roles.network-policy-enforcer.binding = lib.mkForce "shadowable"; }
        baseInstances
        (
          { ref, ... }:
          {
            instances.kube-system.metrics.package = platformService "metrics";
            instances.dbns.legacy.package = platformService "legacy";
            instances.platform-calls.platform-caller = caller ref.kube-system.metrics;
            instances.legacy-calls.legacy-caller = caller ref.dbns.legacy;
          }
        )
      ];
      ms = manifests cluster;
      callerIngress =
        ns:
        builtins.sort builtins.lessThan (
          map (m: m.metadata.name) (
            builtins.filter (
              m:
              (m.metadata.namespace or null) == ns
              && (m.metadata.labels.${kixKeys.policyType} or null) == "caller-ingress"
            ) ms
          )
        );
      egressOf = name: byName name ms;
      platformEgress = egressOf "platform-caller-deployment-app-egress";
    in
    (
      callerIngress "kube-system" == [ ]
      &&
        callerIngress "dbns" == [
          "appns-app-deployment-app-to-db-ingress"
          "legacy-calls-legacy-caller-deployment-app-to-legacy-ingress"
        ]
      && builtins.any (
        r: (r.stubRule or null) == "service-egress" && r.namespace == "kube-system"
      ) platformEgress.spec.egress
    )
    || throw "caller ingress: kube-system ${builtins.toJSON (callerIngress "kube-system")}, dbns ${builtins.toJSON (callerIngress "dbns")}";

  # The gke flavour's `platform-dns` is an optional import, and a workload
  # that dials no Service does not activate it. Its peers still describe
  # where the platform answers DNS, so every DNS rule names them.
  netpol-clouds-dns-peers-from-inactive-platform-import =
    let
      cluster = mkCluster [
        (import ../../flavors/gke.nix)
        netpolOn
        # The test enforcer takes the role from the flavour's own.
        { cluster.roles.network-policy-enforcer.binding = lib.mkForce "shadowable"; }
        { instances.app.web.package = intentPackage { } false; }
      ];
      ms = manifests cluster;
      rule = lib.findFirst (
        r: (r.stubRule or null) == "dns-egress"
      ) null (byName "web-deployment-web-egress" ms).spec.egress;
      platformDnsActive = builtins.any (
        m: m.kind == "PackageInstance" && (m.metadata.name or "") == "platform-dns"
      ) ms;
    in
    (!platformDnsActive && rule.dnsPeers == import ../../flavors/gke-dns-peers.nix)
    || throw "inactive platform-dns: active ${toString platformDnsActive}, rule ${builtins.toJSON rule}";
}
