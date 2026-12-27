# Tests for the gateway contract (kix/contracts/stable/gateway.nix): `check` on
# the provider side, `claims` and `require` on the consumer side,
# kix.expose against envoy-gateway, traefik, and kix.mkImport gateways, and
# the traefik package's refusals and alert rules.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  netpolOn,
  manifests,
  ofKind,
  namesOf,
  byName,
  evalFails,
  containerBase,
  alertRulesOf,
  allSelect,
  prometheusStub,
  ...
}:

let
  contract = kixlib.contracts.gateway;
  # A consumer or provider scope whose `fail` throws.
  scope.fail = kixlib.fail;
  envoyGateway = import ../../../packages/experimental/envoy-gateway;
  traefik = import ../../../packages/experimental/traefik;

  importOut.gatewayRef = {
    name = "shared";
    namespace = "gwns";
  };
  providerOut = importOut // {
    listeners = [
      {
        name = "http";
        port = 80;
        protocol = "HTTP";
      }
    ];
    podSelector."app.kubernetes.io/name" = "proxy";
    podNamespace = "gwns";
    public = true;
  };

  depOf = out: {
    inherit out;
    _meta = {
      namespaceName = "gwns";
      instanceName = "gw";
    };
  };
  succeeds = v: (builtins.tryEval (builtins.deepSeq v true)).success;

  # One Deployment and Service on port 8080, exposed with kix.expose.
  backend = {
    meta.version = "test";
    build = [
      (
        {
          self,
          scope,
          kix,
          ...
        }:
        {
          deployment = scope.mkDeployment {
            name = "web";
            spec = {
              replicas = 1;
              selector.matchLabels = scope.selectorLabels;
              template = {
                metadata.labels = scope.selectorLabels;
                spec.containers = [
                  (
                    {
                      name = "web";
                      image = "web:1";
                      ports = [
                        {
                          name = "http";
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
          service = self.deployment |> kix.service.fromWorkload { name = "web"; } |> scope.mkResource;
          root = self.service;
        }
      )
      (kixlib.expose { service = "service"; })
    ];
  };

  # A cluster with `gateway` in gwns and the backend in appns. `extra` is
  # a further module (network policy, for one).
  exposedVia =
    gateway: extra:
    mkCluster [
      extra
      {
        cluster.domain = "test.local";
        # envoy-gateway and traefik need the Gateway API CRDs, and
        # envoy-gateway its controller.
        instances.gatewayapi.gateway-api.package = import ../../../packages/experimental/gateway-api;
        instances.gwns.envoy-gateway-controller.package = import ../../../packages/experimental/envoy-gateway-controller;
        instances.gwns.gw = gateway;
        instances.appns.web.package = backend;
      }
    ];

  traefikWith =
    config:
    exposedVia {
      package = traefik;
      inherit config;
    } { };
  traefikUnderPolicy =
    config:
    exposedVia {
      package = traefik;
      inherit config;
    } netpolOn;

  # traefik beside a platform import that claims the gatewayApi role at
  # `version` with the CRDs in `kinds`.
  traefikOnImport =
    version: kinds:
    let
      plural = {
        GatewayClass = "gatewayclasses";
        Gateway = "gateways";
        HTTPRoute = "httproutes";
        GRPCRoute = "grpcroutes";
        TCPRoute = "tcproutes";
        TLSRoute = "tlsroutes";
        ReferenceGrant = "referencegrants";
        BackendTLSPolicy = "backendtlspolicies";
        ListenerSet = "listenersets";
      };
      readiness = {
        GatewayClass = "Accepted";
        Gateway = "Programmed";
      };
      entry =
        kind:
        {
          group = "gateway.networking.k8s.io";
          inherit kind;
          plural = plural.${kind};
          version = "v1";
        }
        // lib.optionalAttrs (kind == "GatewayClass") { crdScope = "Cluster"; }
        // lib.optionalAttrs (readiness ? ${kind}) {
          readiness.condition = {
            type = readiness.${kind};
            status = "True";
          };
        };
    in
    mkCluster [
      {
        cluster.domain = "test.local";
        cluster.roles.gatewayApi.binding = "exclusive";
        instances.gatewayapi.platform-gateway-api.package = eval.mkImport {
          roles = [ "gatewayApi" ];
          out = { inherit version; };
          crds = map entry kinds;
        };
        instances.gwns.gw.package = traefik;
      }
    ];
  traefik37Kinds = [
    "GatewayClass"
    "Gateway"
    "HTTPRoute"
    "GRPCRoute"
    "TLSRoute"
    "ReferenceGrant"
    "BackendTLSPolicy"
  ];
  traefikKinds = traefik37Kinds ++ [
    "TCPRoute"
    "ListenerSet"
  ];
in
{
  # A provider out with every field passes `check` unchanged, nulls
  # included; one without listeners, or with only one of podSelector and
  # podNamespace, is refused.
  gateway-check-requires-every-field =
    contract.check scope providerOut == providerOut
    && contract.check scope (
      providerOut
      // {
        podSelector = null;
        podNamespace = null;
      }
    ) ? podSelector
    && !succeeds (contract.check scope importOut)
    && !succeeds (contract.check scope (providerOut // { podNamespace = null; }))
    && !succeeds (contract.check scope (providerOut // { podSelector = { }; }))
    && succeeds (contract.check scope (providerOut // { backendNamespaces = [ "appns" ]; }))
    && !succeeds (contract.check scope (providerOut // { backendNamespaces = "appns"; }))
    && succeeds (
      contract.check scope (
        providerOut
        // {
          backendPods = [
            {
              namespace = "appns";
              podSelector.app = "web";
              ports = [ 8080 ];
            }
          ];
        }
      )
    )
    && !succeeds (contract.check scope (providerOut // { backendPods = [ "appns" ]; }));

  # A consumer accepts an import with only gatewayRef and refuses one
  # without it. A present optional field is still checked.
  gateway-require-needs-only-gatewayRef =
    let
      missing = contract.problems { listeners = [ ]; };
    in
    contract.problems importOut == [ ]
    && contract.problems providerOut == [ ]
    && builtins.length missing == 1
    && lib.hasInfix "gatewayRef is missing" (builtins.head missing)
    && lib.hasInfix "listeners is not" (
      builtins.head (contract.problems (importOut // { listeners = "http"; }))
    )
    && succeeds (contract.require scope (depOf importOut))
    && !succeeds (contract.require scope (depOf { }));

  # An instance claims to be a gateway through out.gatewayRef or the
  # `gateway` alias on the instance or in its package's defaultAliases.
  gateway-claims =
    contract.helpers.claims (depOf importOut)
    && contract.helpers.claims {
      out = { };
      _meta.aliases = [ "gateway" ];
    }
    && contract.helpers.claims {
      out = { };
      _meta.packageMeta.defaultAliases = [ "gateway" ];
    }
    && !contract.helpers.claims (depOf { })
    && !contract.helpers.claims {
      out = { };
      _meta.aliases = [ "otlp" ];
    };

  # An instance merely named `gateway` (a ConfigMap stub in another
  # namespace, standing in for an OpenTelemetry Collector) is no gateway:
  # kix.expose renders no HTTPRoute, and beside ingress-nginx it routes
  # through an Ingress instead of refusing two routers.
  gateway-name-without-contract-is-ignored =
    let
      notGateway = {
        meta.version = "test";
        build = [
          (
            { self, scope, ... }:
            {
              configMap = scope.mkResource {
                apiVersion = "v1";
                kind = "ConfigMap";
                name = "gateway";
                data.a = "b";
              };
              root = self.configMap;
            }
          )
        ];
      };
      clusterWith =
        extra:
        mkCluster [
          extra
          {
            cluster.domain = "test.local";
            instances.other.gateway.package = notGateway;
            instances.appns.web.package = backend;
          }
        ];
      alone = manifests (clusterWith { });
      withIngress = manifests (clusterWith {
        instances.ingress.ingress-nginx.package = import ../../../packages/experimental/ingress-nginx;
      });
    in
    ofKind "HTTPRoute" alone == [ ]
    && byName "web" (ofKind "Ingress" withIngress) != null
    && ofKind "HTTPRoute" withIngress == [ ];

  # kix.expose holds a gateway to the contract: an import without
  # gatewayRef fails, while one with only gatewayRef routes.
  gateway-expose-requires-contract =
    let
      viaImport =
        out:
        exposedVia {
          package = eval.mkImport { inherit out; };
          aliases = [ "gateway" ];
        } { };
      route = byName "web" (ofKind "HTTPRoute" (manifests (viaImport importOut)));
    in
    (builtins.head route.spec.parentRefs).name == "shared"
    && evalFails (viaImport {
      gatewayName = "shared";
    });

  # traefik's root out passes the contract: the HTTPRoute attaches to its
  # Gateway, and under network policy the backend admits the Traefik pods.
  gateway-traefik-routes-and-opens-backend =
    let
      plain = manifests (traefikWith { });
      route = byName "web" (ofKind "HTTPRoute" plain);
      cnps = ofKind "CiliumNetworkPolicy" (manifests (traefikUnderPolicy { }));
      edge = byName "web-from-gateway" cnps;
      rule = builtins.head edge.spec.ingress;
    in
    (
      builtins.head route.spec.parentRefs == {
        name = "gw";
        namespace = "gwns";
      }
      && edge.metadata.namespace == "appns"
      && rule.callerNamespace == "gwns"
      && rule.callerSelector."app.kubernetes.io/name" == "traefik"
      && (builtins.head rule.ports).port == 8080
    )
    || throw "traefik route or edge: ${builtins.toJSON (namesOf cnps)}";

  # envoy-gateway publishes the labels Envoy Gateway puts on the proxy pods
  # of its Gateway, in its own namespace, so the backend admits the proxies.
  gateway-envoy-opens-backend =
    let
      edgeWith =
        config:
        byName "web-from-gateway" (
          ofKind "CiliumNetworkPolicy" (
            manifests (
              exposedVia {
                package = envoyGateway;
                inherit config;
              } netpolOn
            )
          )
        );
      rule = edge: builtins.head edge.spec.ingress;
      plain = rule (edgeWith { });
    in
    (
      plain.callerNamespace == "gwns"
      &&
        plain.callerSelector == {
          "app.kubernetes.io/name" = "envoy";
          "app.kubernetes.io/component" = "proxy";
          "app.kubernetes.io/managed-by" = "envoy-gateway";
          "gateway.envoyproxy.io/owning-gateway-name" = "gw";
          "gateway.envoyproxy.io/owning-gateway-namespace" = "gwns";
        }
      && (builtins.head plain.ports).port == 8080
    )
    || throw "envoy-gateway edge: ${builtins.toJSON plain}";

  # In Gateway mode the instance's annotations, further hostnames, and
  # timeouts reach the HTTPRoute, and the package's filters and extra rules
  # do too, the extra rules first. With an Ingress the hostnames each get a
  # rule, and a package that adds filters is refused.
  gateway-expose-route-options =
    let
      redirect = {
        matches = [
          {
            path = {
              type = "Exact";
              value = "/";
            };
          }
        ];
        filters = [
          {
            type = "RequestRedirect";
            requestRedirect = {
              hostname = "auth.example.com";
              path = {
                type = "ReplaceFullPath";
                replaceFullPath = "/admin/web/console/";
              };
            };
          }
        ];
      };
      header = {
        type = "ResponseHeaderModifier";
        responseHeaderModifier.set = [
          {
            name = "X-Frame-Options";
            value = "DENY";
          }
        ];
      };
      app = exposeArgs: {
        meta.version = "test";
        options.ingress = kixlib.options.ingress;
        build = [
          (builtins.head backend.build)
          (kixlib.expose ({ service = "service"; } // exposeArgs))
        ];
      };
      config.ingress = {
        host = "web.test.local";
        extraHosts = [ "www.test.local" ];
        annotations."external-dns.kubernetes.io/target" = "edge.test.local";
        timeouts.request = "0s";
      };
      viaGateway =
        exposeArgs:
        mkCluster [
          {
            cluster.domain = "test.local";
            instances.gatewayapi.gateway-api.package = import ../../../packages/experimental/gateway-api;
            instances.gwns.envoy-gateway-controller.package = import ../../../packages/experimental/envoy-gateway-controller;
            instances.gwns.gw.package = envoyGateway;
            instances.appns.web = {
              package = app exposeArgs;
              inherit config;
            };
          }
        ];
      viaIngress =
        exposeArgs:
        mkCluster [
          {
            cluster.domain = "test.local";
            instances.ingressns.ingress-nginx.package = import ../../../packages/experimental/ingress-nginx;
            instances.appns.web = {
              package = app exposeArgs;
              inherit config;
            };
          }
        ];
      route = byName "web" (
        ofKind "HTTPRoute" (
          manifests (viaGateway {
            timeouts.request = "30s";
            filters = [ header ];
            extraRules = [ redirect ];
          })
        )
      );
      ingress = byName "web" (ofKind "Ingress" (manifests (viaIngress { })));
    in
    (
      route.spec.hostnames == [
        "web.test.local"
        "www.test.local"
      ]
      && route.metadata.annotations."external-dns.kubernetes.io/target" == "edge.test.local"
      && builtins.length route.spec.rules == 2
      && builtins.head route.spec.rules == redirect
      && (builtins.elemAt route.spec.rules 1).filters == [ header ]
      # The instance's timeouts replace the package's.
      && (builtins.elemAt route.spec.rules 1).timeouts == { request = "0s"; }
      &&
        map (rule: rule.host) ingress.spec.rules == [
          "web.test.local"
          "www.test.local"
        ]
      && evalFails (viaIngress {
        filters = [ header ];
      })
    )
    || throw "expose route options: ${builtins.toJSON route}";

  # An instance's filters follow the package's on the rules Kix builds, and
  # replace the package's filter of the same type. The package's extra rules
  # keep their own. Through an Ingress, and with two of a type that a rule
  # takes once, they fail the build.
  gateway-expose-instance-filters =
    let
      headers = value: {
        type = "ResponseHeaderModifier";
        responseHeaderModifier.set = [
          {
            name = "X-Frame-Options";
            inherit value;
          }
        ];
      };
      extension = name: {
        type = "ExtensionRef";
        extensionRef = {
          group = "gateway.envoyproxy.io";
          kind = "HTTPRouteFilter";
          inherit name;
        };
      };
      extraRule = {
        matches = [
          {
            path = {
              type = "Exact";
              value = "/old";
            };
          }
        ];
        filters = [
          {
            type = "RequestRedirect";
            requestRedirect.path = {
              type = "ReplaceFullPath";
              replaceFullPath = "/";
            };
          }
        ];
      };
      clusterWith =
        routers: exposeArgs: filters:
        mkCluster [
          {
            cluster.domain = "test.local";
            instances = lib.recursiveUpdate routers {
              appns.web = {
                package = {
                  meta.version = "test";
                  options.ingress = kixlib.options.ingress;
                  build = [
                    (builtins.head backend.build)
                    (kixlib.expose ({ service = "service"; } // exposeArgs))
                  ];
                };
                config.ingress = {
                  host = "web.test.local";
                  inherit filters;
                };
              };
            };
          }
        ];
      viaGateway = clusterWith {
        gatewayapi.gateway-api.package = import ../../../packages/experimental/gateway-api;
        gwns.envoy-gateway-controller.package = import ../../../packages/experimental/envoy-gateway-controller;
        gwns.gw.package = envoyGateway;
      };
      viaIngress = clusterWith {
        ingressns.ingress-nginx.package = import ../../../packages/experimental/ingress-nginx;
      };
      rules =
        (byName "web" (
          ofKind "HTTPRoute" (
            manifests (
              viaGateway
                {
                  filters = [
                    (headers "SAMEORIGIN")
                    (extension "from-package")
                  ];
                  extraRules = [ extraRule ];
                }
                [
                  (extension "from-instance")
                  (headers "DENY")
                ]
            )
          )
        )).spec.rules;
    in
    (
      builtins.head rules == extraRule
      &&
        (builtins.elemAt rules 1).filters == [
          (extension "from-package")
          (extension "from-instance")
          (headers "DENY")
        ]
      && ofKind "Ingress" (manifests (viaIngress { } [ ])) != [ ]
      && evalFails (viaIngress { } [ (headers "DENY") ])
      && evalFails (viaGateway { } extraRule.filters)
      && evalFails (
        viaGateway { } [
          (headers "DENY")
          (headers "SAMEORIGIN")
        ]
      )
      && !(evalFails (
        viaGateway { } [
          (extension "one")
          (extension "two")
        ]
      ))
    )
    || throw "expose instance filters: ${builtins.toJSON rules}";

  # A `paths` entry's `methods` becomes one HTTPRoute match per method on
  # its path; an entry without it matches every method. An empty list, an
  # unknown method, and `methods` through an Ingress fail the build.
  gateway-expose-path-methods =
    let
      app = paths: {
        meta.version = "test";
        options.ingress = kixlib.options.ingress;
        build = [
          (builtins.head backend.build)
          (kixlib.expose { inherit paths; })
        ];
      };
      cluster =
        router: paths:
        mkCluster [
          router
          {
            cluster.domain = "test.local";
            instances.appns.web = {
              package = app paths;
              config.ingress.host = "web.test.local";
            };
          }
        ];
      gateway = {
        instances.gatewayapi.gateway-api.package = import ../../../packages/experimental/gateway-api;
        instances.gwns.envoy-gateway-controller.package = import ../../../packages/experimental/envoy-gateway-controller;
        instances.gwns.gw.package = envoyGateway;
      };
      ingress.instances.ingressns.ingress-nginx.package =
        import ../../../packages/experimental/ingress-nginx;
      reads = {
        path = "/v2/";
        service = "service";
        methods = [
          "GET"
          "HEAD"
        ];
      };
      all = {
        path = "/";
        service = "service";
      };
      route = byName "web" (
        ofKind "HTTPRoute" (
          manifests (
            cluster gateway [
              reads
              all
            ]
          )
        )
      );
      matchesOf = i: (builtins.elemAt route.spec.rules i).matches;
      v2 = {
        type = "PathPrefix";
        value = "/v2/";
      };
    in
    (
      matchesOf 0 == [
        {
          path = v2;
          method = "GET";
        }
        {
          path = v2;
          method = "HEAD";
        }
      ]
      &&
        matchesOf 1 == [
          {
            path = {
              type = "PathPrefix";
              value = "/";
            };
          }
        ]
      && evalFails (cluster gateway [ (reads // { methods = [ ]; }) ])
      && evalFails (cluster gateway [ (reads // { methods = [ "get" ]; }) ])
      && evalFails (cluster gateway [ (reads // { methods = "GET"; }) ])
      && evalFails (cluster ingress [ reads ])
      && succeeds (manifests (cluster ingress [ all ]))
    )
    || throw "expose path methods: ${builtins.toJSON route.spec.rules}";

  # A listener that admits namespaces by the label every namespace carries
  # with its own name is checked at evaluation: a route from an admitted
  # namespace attaches with no warning, and one from another namespace
  # fails the build. A selector on any other label is not checked.
  gateway-expose-checks-namespace-selector =
    let
      listenerFor = selector: [
        {
          name = "http";
          port = 80;
          protocol = "HTTP";
          allowedRoutes.namespaces = {
            from = "Selector";
            inherit selector;
          };
        }
      ];
      via =
        selector:
        exposedVia {
          package = envoyGateway;
          config.listeners = listenerFor selector;
        } { };
      warningsOf = cluster: map (w: w.message or w) cluster.instances.appns.web._diagnostics.warnings;
      admitted = via { matchLabels."kubernetes.io/metadata.name" = "appns"; };
      byExpression = via {
        matchExpressions = [
          {
            key = "kubernetes.io/metadata.name";
            operator = "In";
            values = [
              "other"
              "appns"
            ];
          }
        ];
      };
      otherLabel = via { matchLabels.tenant = "a"; };
      selectorWarning = lib.any (lib.hasInfix "label selector");
    in
    (builtins.tryEval (builtins.deepSeq (manifests admitted) true)).success
    && !(selectorWarning (warningsOf admitted))
    && !(selectorWarning (warningsOf byExpression))
    && selectorWarning (warningsOf otherLabel)
    && evalFails (via {
      matchLabels."kubernetes.io/metadata.name" = "tenant-a";
    });

  # On an envoy-gateway instance that redirects HTTP, a host that only a
  # listener in `httpsRedirectExcept` accepts gets an http URL and needs no
  # HTTPS listener. Without the exception no listener accepts its route. A
  # host that an HTTPS listener accepts too gets an https URL.
  gateway-expose-on-listener-without-redirect =
    let
      via =
        hostname: httpsHostname: httpsRedirectExcept:
        exposedVia {
          package = envoyGateway;
          config = {
            httpsRedirect = true;
            inherit httpsRedirectExcept;
            listeners = [
              {
                name = "http";
                port = 80;
                protocol = "HTTP";
              }
              {
                name = "devices";
                port = 80;
                protocol = "HTTP";
                inherit hostname;
                allowedRoutes.namespaces.from = "All";
              }
              {
                name = "https";
                port = 443;
                protocol = "HTTPS";
                hostname = httpsHostname;
                tls.certificateRefs = [ { name = "wildcard"; } ];
                allowedRoutes.namespaces.from = "All";
              }
            ];
          };
        } { };
      urlOf = cluster: cluster.instances.appns.web.raw.exposure.url;
      plainHttp = via "web.test.local" "*.example.com" [ "devices" ];
    in
    urlOf plainHttp == "http://web.test.local"
    && succeeds (manifests plainHttp)
    && evalFails (via "web.test.local" "*.example.com" [ ])
    && urlOf (via "web.test.local" "*.test.local" [ "devices" ]) == "https://web.test.local";

  # Where `backendNamespaces` names pods, an application is refused unless one
  # entry has only labels of its Service's selector, and its pod port, 8080.
  gateway-expose-needs-reachable-pods =
    let
      via =
        backendNamespaces:
        exposedVia {
          package = envoyGateway;
          config = { inherit backendNamespaces; };
        } netpolOn;
      entry = {
        namespace = "appns";
        podSelector."app.kubernetes.io/instance" = "web";
        ports = [ 8080 ];
      };
      accepted = entries: succeeds (manifests (via entries));
    in
    accepted [ entry ]
    && accepted [ (removeAttrs entry [ "ports" ]) ]
    && accepted [ (removeAttrs entry [ "podSelector" ]) ]
    && accepted [
      (entry // { ports = [ 9090 ]; })
      "appns"
    ]
    && accepted [
      (entry // { ports = [ 9090 ]; })
      entry
    ]
    && evalFails (via [ (entry // { ports = [ 80 ]; }) ])
    && evalFails (via [ (entry // { podSelector.app = "other"; }) ])
    && evalFails (via [ (entry // { namespace = "other"; }) ]);

  # An application in a namespace that `backendNamespaces` leaves out is
  # refused, and one in a listed namespace is not. Without network policy
  # nothing limits the proxies, so the list refuses nothing. An import may
  # publish the field too.
  gateway-expose-needs-a-reachable-namespace =
    let
      via =
        backendNamespaces:
        exposedVia {
          package = envoyGateway;
          config = {
            inherit backendNamespaces;
          };
        };
      imported =
        backendNamespaces:
        exposedVia {
          package = eval.mkImport {
            out = importOut // {
              inherit backendNamespaces;
            };
          };
          aliases = [ "gateway" ];
        } netpolOn;
    in
    succeeds (manifests (via [ "appns" ] netpolOn))
    && succeeds (manifests (via null netpolOn))
    && evalFails (via [ "other" ] netpolOn)
    && evalFails (via [ ] netpolOn)
    && succeeds (manifests (via [ "other" ] { }))
    && succeeds (manifests (imported [ "appns" ]))
    && evalFails (imported [ "other" ]);

  # Two Gateways that both answer `gateway` are refused when a package
  # routes through the alias, so a forgotten `aliases = [ ]` cannot send a
  # private application to the public Gateway. With the alias left to one
  # Gateway, an application routes to that one, and to the other only by a
  # ref.
  gateway-two-gateways-need-a-choice =
    let
      twoGateways =
        { privateAliases, web }:
        mkCluster [
          (
            { ref, ... }:
            {
              cluster.domain = "test.local";
              instances.gatewayapi.gateway-api.package = import ../../../packages/experimental/gateway-api;
              instances.gwns.envoy-gateway-controller.package = import ../../../packages/experimental/envoy-gateway-controller;
              instances.edge.public.package = envoyGateway;
              instances.internal.private = {
                package = envoyGateway;
              }
              // privateAliases;
              instances.appns.web = {
                package = backend;
              }
              // web ref;
            }
          )
        ];
      parentOf =
        cluster:
        (builtins.head (byName "web" (ofKind "HTTPRoute" (manifests cluster))).spec.parentRefs).name;
      only.aliases = [ ];
    in
    evalFails (twoGateways {
      privateAliases = { };
      web = _: { };
    })
    &&
      parentOf (twoGateways {
        privateAliases = only;
        web = _: { };
      }) == "public"
    &&
      parentOf (twoGateways {
        privateAliases = only;
        web = ref: { deps.gateway = ref.internal.private; };
      }) == "private";

  # The edge is ingress-only, so a cluster that enforces only egress gets
  # none; the control enforces ingress only.
  gateway-edge-follows-directions =
    let
      edgeUnder =
        directions:
        byName "web-from-gateway" (
          ofKind "CiliumNetworkPolicy" (
            manifests (
              exposedVia { package = traefik; } {
                imports = [ netpolOn ];
                networkPolicy.directions = directions;
              }
            )
          )
        );
    in
    (edgeUnder "egress" == null && edgeUnder "ingress" != null)
    || throw "expected no gateway edge under directions = egress";

  # A Service without a selector gets no edge, which would otherwise select
  # every pod in the namespace. The selected Service beside it still does.
  gateway-edge-skips-selectorless-service =
    let
      twoBackends = {
        meta.version = "test";
        build = [
          (
            { self, scope, ... }:
            {
              deployment = scope.mkDeployment {
                name = "web";
                spec = {
                  replicas = 1;
                  selector.matchLabels = scope.selectorLabels;
                  template = {
                    metadata.labels = scope.selectorLabels;
                    spec.containers = [
                      (
                        {
                          name = "web";
                          image = "web:1";
                          ports = [ { containerPort = 8080; } ];
                        }
                        // containerBase
                      )
                    ];
                  };
                };
              };
              selected = scope.mkResource {
                apiVersion = "v1";
                kind = "Service";
                name = "selected";
                spec = {
                  selector = scope.selectorLabels;
                  ports = [ { port = 8080; } ];
                };
              };
              external = scope.mkResource {
                apiVersion = "v1";
                kind = "Service";
                name = "external";
                spec.ports = [ { port = 9090; } ];
              };
              root = {
                resource = self.selected;
                requires = [ self.deployment ];
              };
            }
          )
          (kixlib.expose {
            paths = [
              {
                path = "/";
                service = "selected";
                port = 8080;
              }
              {
                path = "/ext";
                service = "external";
                port = 9090;
              }
            ];
          })
        ];
      };
      cnps = ofKind "CiliumNetworkPolicy" (
        manifests (mkCluster [
          netpolOn
          {
            cluster.domain = "test.local";
            instances.gwns.gw.package = traefik;
            instances.gatewayapi.gateway-api.package = import ../../../packages/experimental/gateway-api;
            instances.appns.web.package = twoBackends;
          }
        ])
      );
    in
    (byName "selected-from-gateway" cnps != null && byName "external-from-gateway" cnps == null)
    || throw "selectorless edge: ${builtins.toJSON (namesOf cnps)}";

  # Each listener port is an entrypoint, a container port, and a Service
  # port; the Service is a NodePort on kind's absent loadBalancer binding
  # and a LoadBalancer otherwise.
  gateway-traefik-ports-follow-listeners =
    let
      listeners = [
        {
          name = "http";
          port = 8000;
          protocol = "HTTP";
          allowedRoutes.namespaces.from = "All";
        }
      ];
      ms = manifests (traefikWith {
        inherit listeners;
      });
      svc = byName "gw" (ofKind "Service" ms);
      dep = byName "gw" (ofKind "Deployment" ms);
      args = (builtins.head dep.spec.template.spec.containers).args;
      lbType =
        absent:
        (byName "gw" (
          ofKind "Service" (
            manifests (mkCluster [
              {
                cluster.roles.loadBalancer.binding = if absent then "absent" else "exclusive";
                instances.gwns.gw.package = traefik;
                instances.gatewayapi.gateway-api.package = import ../../../packages/experimental/gateway-api;
              }
            ])
          )
        )).spec.type;
    in
    map (p: p.port) svc.spec.ports == [ 8000 ]
    && builtins.elem "--entryPoints.http.address=:8000" args
    # No port below 1024, so no sysctl.
    && !(dep.spec.template.spec.securityContext ? sysctls)
    && lbType true == "NodePort"
    && lbType false == "LoadBalancer";

  # Every refusal fails evaluation, beside a control that evaluates.
  # Traefik keeps a stopping pod for 30 seconds, or as long as the user says.
  gateway-traefik-grace-period =
    let
      seconds =
        config:
        (byName "gw" (ofKind "Deployment" (manifests (traefikWith config))))
        .spec.template.spec.terminationGracePeriodSeconds;
    in
    seconds { } == 30 && seconds { terminationGracePeriodSeconds = 60; } == 60;

  gateway-traefik-refusals =
    let
      fails = config: evalFails (traefikWith config);
      tcp = [
        {
          name = "db";
          port = 5432;
          protocol = "TCP";
        }
      ];
    in
    !evalFails (traefikWith {
      extraArgs = [
        "--log.level=INFO"
        "--providers.kubernetesgateway.statusaddress.ip=192.0.2.1"
        # A value argument is not a flag, even one that reads "ping".
        "--accessLog.filePath"
        "ping"
        "-accesslog=true"
      ];
      env.TZ = "UTC";
      service.spec.externalTrafficPolicy = "Local";
    })
    && !evalFails (traefikUnderPolicy { })
    && fails { extraArgs = [ "--entrypoints.HTTP.address=:81" ]; }
    && fails { extraArgs = [ "--PING=false" ]; }
    && fails { extraArgs = [ "-ping=false" ]; }
    && fails { extraArgs = [ "-entrypoints.http.address=:81" ]; }
    && fails { extraArgs = [ "-providers.kubernetesCRD=true" ]; }
    && fails { extraArgs = [ "--providers.kubernetesGateway.labelSelector=a=b" ]; }
    && fails { extraArgs = [ "--providers.kubernetesGateway.gatewayClass=other" ]; }
    && fails { extraArgs = [ "--providers.kubernetesGateway.statusAddress.service.name=x" ]; }
    && fails { extraArgs = [ "--providers.kubernetesGateway.statusAddress.service.namespace=x" ]; }
    && fails { extraArgs = [ "--providers.kubernetesGateway.experimentalChannel=true" ]; }
    && fails { extraArgs = [ "--metrics.prometheus=true" ]; }
    && fails { extraArgs = [ "--metrics.prometheus.entryPoint=web" ]; }
    && fails { extraArgs = [ "--entryPoints.traefik.address=:9000" ]; }
    && fails { extraArgs = [ "--providers.kubernetesIngressNginx=true" ]; }
    && fails { extraArgs = [ "--providers.knative.namespaces=a" ]; }
    && fails { service.spec.ports = [ { port = 1; } ]; }
    && fails {
      service.spec.externalTrafficPolicy = "Local";
      service.spec.type = "ClusterIP";
    }
    && fails { extraArgs = [ "--providers.kubernetescrd.namespaces=a" ]; }
    && fails { extraArgs = [ "--providers.kubernetesingress" ]; }
    && fails { extraArgs = [ "--configFile=/etc/traefik.yml" ]; }
    && fails { env.TRAEFIK_LOG_LEVEL = "DEBUG"; }
    && fails { service.spec.selector.a = "b"; }
    && fails {
      listeners = [
        {
          name = "http";
          port = 8080;
          protocol = "HTTP";
        }
      ];
    }
    && fails { listeners = tcp; }
    && fails { listeners = [ ]; }
    && evalFails (traefikUnderPolicy {
      listeners = [
        {
          name = "http";
          port = 8000;
          protocol = "HTTP";
        }
      ];
    });

  # A platform import of Gateway API 1.7.0 with every kind Traefik watches
  # serves traefik. One at 1.6.1, or one without ListenerSet and TCPRoute,
  # is refused with K3665.
  gateway-traefik-needs-gateway-api-1-7 =
    !evalFails (traefikOnImport "1.7.0" traefikKinds)
    && evalFails (traefikOnImport "1.6.1" traefikKinds)
    && evalFails (traefikOnImport "1.7.0" traefik37Kinds);

  # traefik's rules select its metrics Service, take their thresholds from
  # the metrics options, and need a prometheus dependency and
  # metrics.enabled.
  gateway-traefik-alerts =
    let
      withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
      rulesOf =
        config: extra:
        alertRulesOf "PrometheusRule" "gw" (
          manifests (
            exposedVia {
              package = traefik;
              inherit config;
            } extra
          )
        );
      rules = rulesOf { } withPrometheus;
      tuned = rulesOf {
        metrics = {
          minCertificateValidity = "21d";
          backendErrorRatio = 0.25;
          backendErrorMinRate = 2;
        };
      } withPrometheus;
    in
    (
      allSelect ''namespace="gwns",service="gw-metrics"'' rules
      &&
        builtins.attrNames rules == [
          "TraefikBackendErrorsHigh"
          "TraefikCertificateExpiringSoon"
          "TraefikDown"
        ]
      && lib.hasSuffix "< 604800" rules.TraefikCertificateExpiringSoon.expr
      && lib.hasSuffix "< 1814400" tuned.TraefikCertificateExpiringSoon.expr
      && lib.hasInfix "> 0.250000 and" tuned.TraefikBackendErrorsHigh.expr
      && lib.hasSuffix "> 2" tuned.TraefikBackendErrorsHigh.expr
      && rulesOf { } { } == null
      && rulesOf { metrics.enabled = false; } withPrometheus == null
    )
    || throw "traefik alerts: ${builtins.toJSON (builtins.attrNames rules)}";
}
