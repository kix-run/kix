# Tests for the oauth2-proxy package: the variables from its options and
# dependencies, the secrets it reads, its alerts, and what it refuses.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  mkCluster,
  netpolOn,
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
      issuerUrl ? "https://login.example.com",
      modules ? [ ],
      instances ? { },
      availability ? { },
    }:
    mkCluster (
      modules
      ++ [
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
                    inherit issuerUrl;
                    credentials = ref.tools.client;
                  };
                };
              };
            }
            // instances;
          }
        )
      ]
    );

  deploymentOf = args: byName "sign-in" (ofKind "Deployment" (manifests (clusterWith args)));
  containerOf = args: builtins.head (deploymentOf args).spec.template.spec.containers;
  # The variables of the proxy, without the prefix, by name.
  envOf =
    args:
    lib.listToAttrs (
      map (
        e: lib.nameValuePair (lib.removePrefix "OAUTH2_PROXY_" e.name) (e.value or e.valueFrom)
      ) (containerOf args).env
    );
  # Throw unless `args` gives each variable in `expected` its value there,
  # where null stands for a variable that is not set.
  hasEnv =
    expected: args:
    let
      env = envOf args;
      got = lib.mapAttrs (name: _: env.${name} or null) expected;
    in
    got == expected || throw "oauth2-proxy variables: ${builtins.toJSON got}";
in
{
  # The upstream's address, the provider, and the redirect address come from
  # the dependencies and the route.
  oauth2-proxy-env =
    hasEnv {
      UPSTREAMS = "http://reports.tools.svc.cluster.local:3000/";
      OIDC_ISSUER_URL = "https://login.example.com";
      REDIRECT_URL = "https://reports.example.com/oauth2/callback";
      SCOPE = "openid email profile";
      COOKIE_SECURE = "true";
      COOKIE_EXPIRE = "12h";
      COOKIE_SAMESITE = "lax";
      INSECURE_OIDC_SKIP_NONCE = "false";
      # Forwarding headers count only when an instance asks for it.
      REVERSE_PROXY = null;
    } { }
    && !((containerOf { }) ? args);

  # Domains, groups, or both decide who may sign in. With groups alone, every
  # domain passes.
  oauth2-proxy-who-may-sign-in =
    hasEnv
      {
        EMAIL_DOMAINS = "example.com,example.org";
        ALLOWED_GROUPS = null;
      }
      {
        config.emailDomains = [
          "example.com"
          "example.org"
        ];
      }
    &&
      hasEnv
        {
          EMAIL_DOMAINS = "*";
          ALLOWED_GROUPS = "finance,audit";
        }
        {
          config = {
            emailDomains = [ ];
            allowedGroups = [
              "finance"
              "audit"
            ];
          };
        }
    && evalFails (clusterWith {
      config.emailDomains = [ ];
    })
    && evalFails (clusterWith {
      config.emailDomains = [ "@example.com" ];
    })
    # The proxy reads a comma as the start of the next group.
    && evalFails (clusterWith {
      config.allowedGroups = [ "cn=finance,ou=groups" ];
    });

  # The cookie holds the provider's tokens only when the proxy needs them to
  # ask the provider again.
  oauth2-proxy-cookie-refresh =
    hasEnv {
      COOKIE_REFRESH = null;
      SESSION_COOKIE_MINIMAL = "true";
    } { }
    && hasEnv {
      COOKIE_REFRESH = "5m";
      SESSION_COOKIE_MINIMAL = "false";
    } { config.cookieRefresh = "5m"; }
    && evalFails (clusterWith {
      config.cookieRefresh = "5 minutes";
    });

  # A browser keeps no Secure cookie from a plain HTTP address. An address in
  # `env` replaces the route's, and needs no route.
  oauth2-proxy-redirect-address =
    hasEnv {
      REDIRECT_URL = "http://reports.example.com/oauth2/callback";
      COOKIE_SECURE = "false";
    } { scheme = "http"; }
    &&
      hasEnv
        {
          REDIRECT_URL = "https://reports.example.net/oauth2/callback";
          COOKIE_SECURE = "true";
        }
        {
          host = null;
          config.env.OAUTH2_PROXY_REDIRECT_URL = "https://reports.example.net/oauth2/callback";
        };

  # The proxy reaches the port in the provider's address, and no other port
  # outside the cluster.
  oauth2-proxy-provider-egress =
    let
      worldPorts =
        issuerUrl:
        lib.concatMap (r: lib.optionals ((r.to or null) == "world") (map (p: p.port) r.ports)) (
          lib.concatMap (p: p.spec.egress or [ ]) (
            builtins.filter (p: lib.hasPrefix "sign-in" p.metadata.name) (
              ofKind "CiliumNetworkPolicy" (
                manifests (clusterWith {
                  inherit issuerUrl;
                  modules = [ netpolOn ];
                })
              )
            )
          )
        );
      got = map worldPorts [
        "https://login.example.com"
        "https://login.example.com:8443/realms/main"
      ];
    in
    got == [
      [ 443 ]
      [ 8443 ]
    ]
    || throw "oauth2-proxy provider ports: ${builtins.toJSON got}";

  # ingress-nginx takes a session cookie of more than 4k.
  oauth2-proxy-header-buffer =
    (byName "sign-in" (ofKind "Ingress" (manifests (clusterWith { }))))
    .metadata.annotations."nginx.ingress.kubernetes.io/proxy-buffer-size" == "16k";

  # The client and the cookie secret are read from their Secrets, and a change
  # of either restarts the pods.
  oauth2-proxy-secrets =
    let
      env = envOf { };
      keyOf = name: env.${name}.secretKeyRef.key;
      annotations = (deploymentOf { }).spec.template.metadata.annotations;
    in
    (
      keyOf "CLIENT_ID" == "clientId"
      && keyOf "CLIENT_SECRET" == "clientSecret"
      && keyOf "COOKIE_SECRET" == "cookie-secret"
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
    # A variable an option owns, and one the package leaves free.
    && evalFails (clusterWith {
      config.env.OAUTH2_PROXY_EMAIL_DOMAINS = "*";
    })
    && !(evalFails (clusterWith {
      config.env.OAUTH2_PROXY_SKIP_AUTH_ROUTES = "GET=^/health$";
    }))
    && evalFails (clusterWith {
      config.env.OAUTH2_PROXY_CLIENT_SECRET = "literal";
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
