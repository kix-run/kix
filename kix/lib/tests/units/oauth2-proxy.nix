# Tests for the oauth2-proxy package: the flags from its options and
# dependencies, the secrets it reads, its alerts, and what it refuses.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  containerBase,
  alertRulesOf,
  allSelect,
  prometheusStub,
  eval,
  evalFails,
  ...
}:

let
  proxyPackage = import ../../../packages/experimental/oauth2-proxy;
  secretPackage = import ../../../packages/stable/secret;
  serviceRefPackage = import ../../../packages/experimental/service-ref;

  clusterWith =
    {
      config ? { },
      scheme ? "https",
      host ? "reports.example.com",
      domain ? null,
      instances ? { },
      availability ? { },
    }:
    mkCluster [
      (
        { ref, ... }:
        {
          cluster = { inherit domain; };
          instances.edge.ingressNginx.package = eval.mkImport {
            out = {
              ingressClassName = "nginx";
              externalRouter = { inherit scheme; };
            };
          };
          instances.monitoring.prometheus.package = prometheusStub;
          instances.tools = {
            reports = {
              package = serviceRefPackage;
              config = {
                selector.app = "reports";
                ports = [ { port = 3000; } ];
              };
            };
            sign-in = {
              package = proxyPackage;
              deps.upstream = ref.tools.reports;
              config = {
                ingress = { inherit host; };
                emailDomains = [ "example.com" ];
              }
              // config;
            }
            // availability;
            cookie = {
              package = secretPackage;
              aliases = [ "cookieSecret" ];
              config.stringData.cookie-secret = "0123456789abcdef";
            };
            client = {
              package = secretPackage;
              config.stringData = {
                clientId = "reports";
                clientSecret = "test value";
              };
            };
            provider = {
              aliases = [ "oidc" ];
              package = eval.mkImport {
                scope = "namespace";
                out = {
                  issuerUrl = "https://login.example.com";
                  credentials = ref.tools.client;
                };
              };
            };
          }
          // instances;
        }
      )
    ];

  deploymentOf = args: byName "sign-in" (ofKind "Deployment" (manifests (clusterWith args)));
  containerOf = args: builtins.head (deploymentOf args).spec.template.spec.containers;
  hasFlags = flags: args: lib.all (f: builtins.elem f (containerOf args).args) flags;
in
{
  # The upstream's address, the provider, and the redirect address come from
  # the dependencies and the route.
  oauth2-proxy-flags =
    hasFlags [
      "--upstream=http://reports.tools.svc.cluster.local:3000/"
      "--oidc-issuer-url=https://login.example.com"
      "--redirect-url=https://reports.example.com/oauth2/callback"
      "--email-domain=example.com"
      "--scope=openid email profile"
      "--cookie-secure=true"
      "--approval-prompt=auto"
    ] { }
    # Forwarding headers count only when an instance asks for it.
    && !(lib.any (lib.hasPrefix "--reverse-proxy") (containerOf { }).args)
    && !(lib.any (lib.hasPrefix "--allowed-group") (containerOf { }).args)
    &&
      hasFlags
        [
          "--email-domain=*"
          "--allowed-group=finance"
          "--allowed-group=audit"
        ]
        {
          config = {
            emailDomains = [ "*" ];
            allowedGroups = [
              "finance"
              "audit"
            ];
          };
        }
    || throw "oauth2-proxy flags: ${builtins.toJSON (containerOf { }).args}";

  # A browser keeps no Secure cookie from a plain HTTP address.
  oauth2-proxy-cookie-follows-the-scheme = hasFlags [
    "--redirect-url=http://reports.example.com/oauth2/callback"
    "--cookie-secure=false"
  ] { scheme = "http"; };

  # The client and the cookie secret are read from their Secrets, and a change
  # of either restarts the pods.
  oauth2-proxy-secrets =
    let
      env = lib.listToAttrs (map (e: lib.nameValuePair e.name e) (containerOf { }).env);
      keyOf = name: env.${name}.valueFrom.secretKeyRef.key;
      annotations = (deploymentOf { }).spec.template.metadata.annotations;
    in
    (
      keyOf "OAUTH2_PROXY_CLIENT_ID" == "clientId"
      && keyOf "OAUTH2_PROXY_CLIENT_SECRET" == "clientSecret"
      && keyOf "OAUTH2_PROXY_COOKIE_SECRET" == "cookie-secret"
      && annotations ? "checksum/oidc-client"
      && annotations ? "checksum/cookie-secret"
    )
    || throw "oauth2-proxy secrets: ${builtins.toJSON env}";

  oauth2-proxy-alerts =
    let
      rules = alertRulesOf "PrometheusRule" "sign-in" (manifests (clusterWith { }));
    in
    (
      builtins.attrNames rules == [
        "OAuth2ProxyDown"
        "OAuth2ProxyServerErrors"
      ]
      && allSelect ''job="sign-in",namespace="tools"'' rules
    )
    || throw "oauth2-proxy alerts: ${builtins.toJSON rules}";

  # An application with an address of its own, such as the route that
  # `kix.expose` derives from `cluster.domain`, is refused, unless the part is
  # removed or `acceptedRoutes` names it. A route in a list of resources counts
  # too, and a published value that nothing reads stays unread.
  oauth2-proxy-refuses-another-way-in =
    let
      with' =
        {
          serviceType ? "ClusterIP",
          exposed ? true,
          parts ? (_: { }),
          published ? (_: { }),
          instance ? { },
          config ? { },
        }:
        clusterWith {
          inherit config;
          domain = "example.org";
          instances.reports = {
            package =
              { kix, ... }:
              {
                meta.version = "test";
                options.ingress = kix.options.ingress;
                build = [
                  (
                    { self, scope, ... }:
                    {
                      deployment = scope.mkDeployment {
                        name = "reports";
                        spec = {
                          replicas = 1;
                          selector.matchLabels = scope.selectorLabels;
                          template.spec.containers = [
                            (
                              {
                                name = "reports";
                                image = "reports:1";
                                ports = [ (kix.port "http" 3000) ];
                              }
                              // containerBase
                            )
                          ];
                        };
                      };
                      service =
                        self.deployment
                        |> kix.service.fromWorkload {
                          name = "reports";
                          type = serviceType;
                        }
                        |> scope.mkResource;
                      root = {
                        resource = self.service;
                        out = self.service.out // published scope;
                      };
                    }
                  )
                  ({ scope, ... }: parts scope)
                ]
                ++ lib.optional exposed (
                  kix.expose {
                    service = "service";
                  }
                );
              };
          }
          // instance;
        };
      # A part that is a list with a route in it.
      listed = scope: {
        routes = [
          (scope.mkResource {
            apiVersion = "networking.k8s.io/v1";
            kind = "Ingress";
            name = "reports-admin";
            spec.defaultBackend.service = {
              name = "reports";
              port.number = 3000;
            };
          })
        ];
      };
    in
    evalFails (with' { })
    && !(evalFails (with' {
      instance.partsOverlays = [ (_: _: _: { route = null; }) ];
    }))
    && !(evalFails (with' {
      config.acceptedRoutes = [ "Ingress/reports" ];
    }))
    && evalFails (with' {
      config.acceptedRoutes = [ "Ingress/other" ];
    })
    && evalFails (with' {
      exposed = false;
      serviceType = "LoadBalancer";
    })
    && !(evalFails (with' {
      exposed = false;
    }))
    && evalFails (with' {
      exposed = false;
      parts = listed;
    })
    && !(evalFails (with' {
      exposed = false;
      parts = listed;
      config.acceptedRoutes = [ "Ingress/reports-admin" ];
    }))
    && !(evalFails (with' {
      exposed = false;
      published = scope: {
        adminUrl = scope.fail { message = "Nothing reads this address."; };
      };
    }));

  # Each refusal has the control beside it that differs in that one setting.
  oauth2-proxy-refusals =
    !(evalFails (clusterWith { }))
    # No route, so no redirect address.
    && evalFails (clusterWith {
      host = null;
    })
    # A flag an option owns, and one the package leaves free.
    && evalFails (clusterWith {
      config.extraArgs = [ "--email-domain=*" ];
    })
    && !(evalFails (clusterWith {
      config.extraArgs = [ "--skip-auth-route=GET=^/health$" ];
    }))
    && evalFails (clusterWith {
      config.env.OAUTH2_PROXY_CLIENT_SECRET = "literal";
    })
    && evalFails (clusterWith {
      config.emailDomains = [ ];
    })
    && evalFails (clusterWith {
      config.emailDomains = [ "@example.com" ];
    })
    # A secret without the key, and an upstream with no address.
    && evalFails (clusterWith {
      instances.cookie = {
        package = secretPackage;
        aliases = [ "cookieSecret" ];
        config.stringData.cookie = "0123456789abcdef";
      };
    })
    && evalFails (clusterWith {
      instances.reports = {
        package = secretPackage;
        config.stringData.key = "test value";
      };
    });
}
