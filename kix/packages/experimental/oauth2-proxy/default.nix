# oauth2-proxy: a sign-in in front of an application that has none.
#
# Installs the proxy's Deployment and Service, its route (`kix.expose`), and,
# with a `prometheus` dependency and `metrics.enabled`, a ServiceMonitor and a
# PrometheusRule. A visitor signs in at the OpenID Connect provider, and the
# proxy then passes the requests on to the application.
#
# Who may sign in: whose email domain is in `emailDomains`, who is in a group of
# `allowedGroups`, or, with both set, who meets both. The build stops when
# neither is set.
#
# For how long: 12 hours (`env.OAUTH2_PROXY_COOKIE_EXPIRE`). Until then the
# proxy does not ask the provider again, so somebody who is disabled there or
# taken out of a group keeps access. `cookieRefresh` asks again at an interval,
# and each time the provider agrees, the 12 hours start again.
#
# What else reaches the application: nothing stops a request that goes to it
# another way. The build stops when the application's instance has an Ingress, a
# route such as an HTTPRoute, or a Service of type LoadBalancer or NodePort,
# unless `acceptedRoutes` names it. Kix sees only the objects of that instance,
# so a route to the application from another one passes. With default deny in its
# namespace only the proxy and the application's other consumers reach it.
#
# Dependencies:
#   upstream (required)      the application: an instance or a Service that
#                            publishes `out.fqdn` and `out.port`, spoken to
#                            over plain HTTP. Wire it with
#                            `deps.upstream = ref.<ns>.<instance>`.
#   oidc (required)          the proxy's client at the provider
#                            (`kix.contracts.oidc`): an `oidc-client`
#                            instance, or a `kix.mkImport`.
#   cookieSecret (required)  a secret with the key `cookie-secret`, which
#                            encrypts the session cookies: 16, 24, or 32
#                            characters. `openssl rand -hex 16` makes one.
#   gateway, ingressNginx, clusterIssuer
#                            the route and its certificate, as `kix.expose`
#                            takes them.
#   prometheus (optional)    the scraper whose builders it uses.
#
# Minimal instances, for an application `reports`. At the provider, register the
# redirect address `https://reports.example.com/oauth2/callback`.
#
#   instances.tools = {
#     # Without this line the application gets a route of its own on a cluster
#     # with `cluster.domain`, and the build stops.
#     reports.partsOverlays = [ (_: _: _: { route = null; }) ];
#     reports-login = {
#       package = packages.secret;
#       config.source = ./secrets/reports-login.sops.yaml;
#       config.keys = [ "clientId" "clientSecret" "cookie-secret" ];
#     };
#     reports-provider.package = kix.mkImport {
#       scope = "namespace";
#       out = {
#         issuerUrl = "https://login.example.com";
#         credentials = ref.tools.reports-login;
#       };
#     };
#     reports-sign-in = {
#       package = packages.experimental.oauth2-proxy;
#       deps = {
#         upstream = ref.tools.reports;
#         oidc = ref.tools.reports-provider;
#         cookieSecret = ref.tools.reports-login;
#       };
#       config = {
#         ingress.host = "reports.example.com";
#         emailDomains = [ "example.com" ];
#       };
#     };
#   };
#
# What the application receives: `X-Forwarded-User`, `X-Forwarded-Email`,
# `X-Forwarded-Preferred-Username`, and `X-Forwarded-Groups` say who the
# visitor is. The first is the provider's user ID. The proxy removes any that
# the visitor sent.
#
# Forwarding headers: the proxy ignores `X-Forwarded-*` and `X-Real-IP` from
# callers. `env.OAUTH2_PROXY_REVERSE_PROXY` and
# `env.OAUTH2_PROXY_TRUSTED_PROXY_IPS` change that.
#
# Sessions are in the visitor's cookie, encrypted with `cookieSecret`. The
# pods keep nothing, and a new `cookieSecret` signs everyone out.
#
# Availability: one replica at `none`, two from `pod` up.
#
# Network policy: the proxy reaches the application, and the port of the
# provider's address on every host outside the cluster. A provider inside the
# cluster needs an entry in `networkPolicy.platformIntents`.
#
# Alerts:
#   OAuth2ProxyDown (critical)          no proxy answers its scrape, so nobody
#                                       reaches the application.
#   OAuth2ProxyServerErrors (warning)   more than 5% of the answers are 5xx:
#                                       the application does not answer, or the
#                                       sign-in fails.
#
# `out`: the Service's `name`, `fqdn`, and `port`, and `version`.
#
# Escape hatch: `env` takes every other setting as `OAUTH2_PROXY_<NAME>`.
#
# Limits: one application over HTTP. An application that speaks TLS inside the
# cluster is untested.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "v7.15.6";
  name = scope.instanceName;
  httpPort = 4180;
  metricsPort = 44180;
in
{
  meta = {
    version = release;
    description = "OAuth2 Proxy: a sign-in in front of an application";
    owner = "platform";
  };

  assertions =
    { config, deps, ... }:
    let
      upstream = deps.upstream or { };
      # Return the typed values in `v`, in nested sets and lists.
      typedIn =
        v:
        if builtins.isList v then
          builtins.concatMap typedIn v
        else if !(builtins.isAttrs v) then
          [ ]
        else if v ? _type then
          [ v ]
        else
          builtins.concatMap typedIn (builtins.attrValues v);
      resources = builtins.filter (r: r._type == "k8s-resource") (
        typedIn (
          removeAttrs (upstream.raw or upstream) [
            "meta"
            "root"
          ]
        )
      );
      isWayIn =
        m:
        m.kind == "Ingress"
        || lib.hasSuffix "Route" m.kind
        || (
          m.kind == "Service"
          && builtins.elem (m.spec.type or null) [
            "LoadBalancer"
            "NodePort"
          ]
        );
      waysIn = lib.unique (
        map (m: "${m.kind}/${m.metadata.name}") (builtins.filter isWayIn (map (r: r.rawManifest) resources))
      );
      open = lib.subtractLists config.acceptedRoutes waysIn;
    in
    [
      {
        assertion = config.emailDomains != [ ] || config.allowedGroups != [ ];
        option = "emailDomains";
        message = "Neither `emailDomains` nor `allowedGroups` is set, so the proxy does not know who may sign in.";
        fix = "Set `emailDomains`, `allowedGroups`, or both. `emailDomains = [ \"*\" ];` admits every account the provider lets in.";
      }
      # An application with an address of its own can be reached without a sign-in.
      {
        assertion = open == [ ];
        dependency = "upstream";
        message = "The application can also be reached without this sign-in, through ${lib.concatStringsSep ", " open}.";
        fix = "Remove it from the application's instance. The route of `kix.expose` goes with `partsOverlays = [ (_: _: _: { route = null; }) ];` there. If it is meant, add it to `acceptedRoutes`.";
      }
    ];

  options = {
    image = kix.options.image {
      repository = "quay.io/oauth2-proxy/oauth2-proxy";
      tag = release;
      digest = "sha256:c3415e8660af553f5e18f5d90db050614c02493c0ac6260ac59442f6d9b12048";
    };

    emailDomains = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[^[:space:],@]+");
      default = [ ];
      example = [ "example.com" ];
      description = "Email domains whose accounts may sign in. The empty list leaves the choice to `allowedGroups`. `[ \"*\" ]` admits every account the provider lets in, which at a public provider is everyone.";
    };

    allowedGroups = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[^,]+");
      default = [ ];
      example = [ "finance" ];
      description = "Groups whose members may sign in. With `emailDomains` set too, a visitor needs both. The provider must send the groups in the claim `groups`, or in the one `env.OAUTH2_PROXY_OIDC_GROUPS_CLAIM` names. Some providers send them only when `oidc.scopes` has `groups`.";
    };

    cookieRefresh = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "([0-9]+[hms])+");
      default = null;
      example = "5m";
      description = "How often the proxy asks the provider again whether a visitor may still sign in, and in which groups the visitor is. Null: somebody removed at the provider keeps access until the session ends, at most 12 hours after the sign-in. Set: they are refused at the first request after the interval. Each time the provider agrees, the 12 hours start again. The provider must give a refresh token, which some do only when `oidc.scopes` has `offline_access`. Without one, access lasts until the ID token ends. Leave this null if the provider replaces the refresh token at each use, because requests sent at the same time then sign the visitor out. With Dex v2.46.1 they do so too, so leave it null there.";
    };

    acceptedRoutes = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [ ];
      example = [ "Ingress/reports-api" ];
      description = "Ways to the application that are meant to work without this sign-in, each as `<Kind>/<name>`. The build stops at an Ingress, a route, or a Service of type LoadBalancer or NodePort of the application's instance that is not in the list.";
    };

    oidc = kix.contracts.oidc.options {
      scopes = [
        "openid"
        "email"
        "profile"
      ];
    };

    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "32Mi";
      };
      limits = {
        cpu = "500m";
        memory = "128Mi";
      };
    };

    env = kix.options.env // {
      description = "More settings of oauth2-proxy, each as `OAUTH2_PROXY_<NAME>`: a string, a `fieldRef` source, or a `secretKeyRef` source. Commas separate the entries of a list, such as `OAUTH2_PROXY_SKIP_AUTH_ROUTES`, whose paths are open to everyone. `OAUTH2_PROXY_UPSTREAM_TIMEOUT` is the time the application has to begin its answer (`30s`). `OAUTH2_PROXY_REDIRECT_URL` replaces the address of the route. Null removes a default. The proxy ignores a name it does not know.";
    };

    ingress = kix.options.ingress;
    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        upstream,
        oidc,
        cookieSecret,
        ...
      }:
      let
        application =
          if builtins.isString (upstream.out.fqdn or null) && (upstream.out.port or null) != null then
            "http://${upstream.out.fqdn}:${toString upstream.out.port}/"
          else
            scope.fail {
              dependency = "upstream";
              message = "deps.upstream publishes no `out.fqdn` and `out.port`, so the proxy does not know where to pass requests on.";
              fix = "Wire the application's instance or its Service with deps.upstream = ref.<ns>.<instance>, or a packages.experimental.service-ref for a Service that Kix does not render.";
            };

        client = kix.contracts.oidc.helpers.client { inherit scope oidc; };
        cookie = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "cookieSecret";
          dep = cookieSecret;
          keys = [ "cookie-secret" ];
        };

        redirectUrl =
          if builtins.isString (config.env.OAUTH2_PROXY_REDIRECT_URL or null) then
            config.env.OAUTH2_PROXY_REDIRECT_URL
          else
            "${self.exposure.url}/oauth2/callback";

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            defaults = {
              OAUTH2_PROXY_REDIRECT_URL = redirectUrl;
              OAUTH2_PROXY_CODE_CHALLENGE_METHOD = "S256";
              # oauth2-proxy accepts a sign-in without checking its nonce unless
              # this is false.
              OAUTH2_PROXY_INSECURE_OIDC_SKIP_NONCE = "false";
              # The proxy's own default, `force`, asks the provider for the
              # visitor's consent at every sign-in.
              OAUTH2_PROXY_APPROVAL_PROMPT = "auto";
              OAUTH2_PROXY_SKIP_PROVIDER_BUTTON = "true";
              OAUTH2_PROXY_SILENCE_PING_LOGGING = "true";
              OAUTH2_PROXY_COOKIE_EXPIRE = "12h";
              # A browser sends the cookie with a link from another site, and not
              # with a form or a script there.
              OAUTH2_PROXY_COOKIE_SAMESITE = "lax";
              # A browser keeps no Secure cookie from a plain HTTP address, so
              # the sign-in would never end there.
              OAUTH2_PROXY_COOKIE_SECURE = lib.boolToString (lib.hasPrefix "https://" redirectUrl);
              # The proxy needs the provider's tokens in the cookie only to ask
              # again. With them it can outgrow the header limit of a server.
              OAUTH2_PROXY_SESSION_COOKIE_MINIMAL = lib.boolToString (config.cookieRefresh == null);
            };
            owned = [
              {
                vars = {
                  OAUTH2_PROXY_HTTP_ADDRESS = "0.0.0.0:${toString httpPort}";
                  OAUTH2_PROXY_METRICS_ADDRESS = "0.0.0.0:${toString metricsPort}";
                };
                reason = "The Service, the probes, and the scrape use these ports.";
              }
              {
                vars.OAUTH2_PROXY_UPSTREAMS = application;
                from = "the upstream dependency";
                fix = "Wire another application through deps.upstream.";
              }
              {
                vars = {
                  OAUTH2_PROXY_PROVIDER = "oidc";
                  OAUTH2_PROXY_OIDC_ISSUER_URL = client.issuerUrl;
                  OAUTH2_PROXY_CLIENT_ID = client.credentials.out.keyRef "clientId";
                  OAUTH2_PROXY_CLIENT_SECRET = client.credentials.out.keyRef "clientSecret";
                };
                names = [ "OAUTH2_PROXY_CLIENT_SECRET_FILE" ];
                from = "the oidc dependency";
                fix = "Wire another client through deps.oidc.";
              }
              {
                vars.OAUTH2_PROXY_COOKIE_SECRET = cookie.out.keyRef "cookie-secret";
                names = [ "OAUTH2_PROXY_COOKIE_SECRET_FILE" ];
                from = "the cookieSecret dependency";
                fix = "Wire another secret through deps.cookieSecret.";
              }
              (ofOption "oidc.scopes" {
                OAUTH2_PROXY_SCOPE = lib.concatStringsSep " " config.oidc.scopes;
              })
              (ofOption "emailDomains" {
                # The proxy refuses to start without a domain.
                OAUTH2_PROXY_EMAIL_DOMAINS =
                  if config.emailDomains == [ ] then "*" else lib.concatStringsSep "," config.emailDomains;
              })
              (ofOption "allowedGroups" {
                OAUTH2_PROXY_ALLOWED_GROUPS =
                  if config.allowedGroups == [ ] then null else lib.concatStringsSep "," config.allowedGroups;
              })
              (ofOption "cookieRefresh" { OAUTH2_PROXY_COOKIE_REFRESH = config.cookieRefresh; })
            ];
          } config.env
        );
        ofOption = option: vars: {
          inherit vars;
          from = "the ${option} option";
          fix = "Set ${option} instead.";
        };
      in
      {
        deployment = scope.mkDeployment {
          inherit name;
          spec = {
            replicas = kix.availability.pick availability {
              none = 1;
              pod = 2;
              node = 2;
              zone = 2;
            };
            selector.matchLabels = scope.selectorLabels;
            template = {
              # The proxy reads both secrets at start. A Secret that Kix does
              # not build has no hash.
              metadata.annotations = lib.filterAttrs (_: v: v != null) {
                "checksum/oidc-client" = client.credentials.out.contentHash or null;
                "checksum/cookie-secret" = cookie.out.contentHash or null;
              };
              spec = {
                automountServiceAccountToken = false;
                # Kubernetes' default. The proxy ends open requests on SIGTERM.
                terminationGracePeriodSeconds = 30;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 65532;
                  runAsGroup = 65532;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  {
                    name = "oauth2-proxy";
                    image = kix.image.ref config.image;
                    imagePullPolicy = config.image.pullPolicy;
                    inherit env;
                    ports = [
                      (kix.port "http" httpPort)
                      (kix.port "metrics" metricsPort)
                    ];
                    inherit (config) resources;
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                    readinessProbe.httpGet = {
                      path = "/ready";
                      port = "http";
                    };
                    livenessProbe.httpGet = {
                      path = "/ping";
                      port = "http";
                    };
                  }
                ];
              };
            };
          };
        };

        service =
          self.deployment
          |> kix.service.fromWorkload {
            inherit name;
            ports = [
              {
                name = "http";
                port = 80;
                targetPort = "http";
                protocol = "TCP";
              }
              {
                name = "metrics";
                port = metricsPort;
                targetPort = "metrics";
                protocol = "TCP";
              }
            ];
          }
          |> scope.mkResource;

        providerEgress = kix.contracts.oidc.helpers.egressPolicy {
          inherit scope client;
          name = "${name}-provider-egress";
          selector = self.deployment.out.selector;
        };

        root = {
          resource = self.service;
          out.version = kix.image.version config.image;
          requires = builtins.filter (part: part != null) [
            self.deployment
            self.providerEgress
          ];
        };
      }
    )

    (kix.expose {
      service = "service";
      # With `cookieRefresh`, or for a visitor in many groups, the cookie is
      # larger than the 4k that ingress-nginx takes, which then answers 502.
      defaultAnnotations."nginx.ingress.kubernetes.io/proxy-buffer-size" = "16k";
    })

    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      let
        job = ''job="${name}",namespace="${scope.namespaceName}"'';
        rate = matcher: "sum(rate(oauth2_proxy_requests_total{${job}${matcher}}[10m]))";
      in
      kix.monitor {
        service = "service";
        alerts = {
          OAuth2ProxyDown = {
            expr = kix.targetDownExpr { selector = job; };
            "for" = "5m";
            severity = "critical";
            summary = "The sign-in in front of an application is down.";
            description = "No oauth2-proxy pod of ${scope.namespaceName}/${name} answers its scrape, so nobody reaches the application behind it. Read the pods' logs: a pod stops at start when it cannot read the provider's configuration.";
          };
          OAuth2ProxyServerErrors = {
            expr = "${rate '',code=~"5.."''} / ${rate ""} > 0.05 and ${rate '',code=~"5.."''} > 0.02";
            "for" = "10m";
            severity = "warning";
            summary = "The sign-in in front of an application answers with server errors.";
            description = "{{ $value | humanizePercentage }} of the answers of oauth2-proxy ${scope.namespaceName}/${name} are server errors. Either the application behind it does not answer (502), or the sign-in fails at the provider (500). The pods' logs say which.";
          };
        };
      } args
    )
  ];
}
