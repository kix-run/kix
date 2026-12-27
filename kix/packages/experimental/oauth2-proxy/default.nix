# oauth2-proxy: a sign-in in front of an application that has none.
#
# Installs the proxy's Deployment and Service, its route (`kix.expose`), and,
# with a `prometheus` dependency and `metrics.enabled`, a ServiceMonitor and a
# PrometheusRule. A visitor signs in at the OpenID Connect provider, and the
# proxy then passes the requests on to the application.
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
# Minimal instances, beside an application `reports` with no route of its own:
#
#   instances.tools = {
#     reports-sign-in = {
#       package = packages.experimental.oauth2-proxy;
#       deps.upstream = ref.tools.reports;
#       config = {
#         ingress.host = "reports.example.com";
#         emailDomains = [ "example.com" ];
#       };
#     };
#     # Without this line the application gets a route of its own on a cluster
#     # with `cluster.domain`, and the build stops.
#     reports.partsOverlays = [ (_: _: _: { route = null; }) ];
#     reports-cookie = {
#       package = packages.secret;
#       aliases = [ "cookieSecret" ];
#       config.source = ./secrets/reports-cookie.sops.yaml;
#       config.keys = [ "cookie-secret" ];
#     };
#     reports-oidc.package = kix.mkImport {
#       scope = "namespace";
#       aliases = [ "oidc" ];
#       out = {
#         issuerUrl = "https://login.example.com";
#         credentials = ref.tools.reports-oidc-client;
#       };
#     };
#   };
#
# At the provider, register the redirect address
# `https://<ingress.host>/oauth2/callback`.
#
# What protects the application: the proxy checks every request that comes
# through it, and nothing stops a request that goes to the application another
# way. The build stops when the application's instance has an Ingress, a route
# such as an HTTPRoute, or a Service of type LoadBalancer or NodePort, unless
# `acceptedRoutes` names it. Kix sees only the objects of that instance, so a
# route to the application from another one passes. With default deny in its
# namespace only the proxy and the application's other consumers reach it.
#
# Who may sign in: everyone at the provider whose email domain is in
# `emailDomains`, and, when `allowedGroups` is set, who is in one of those
# groups too. Paths open to everyone take `extraArgs`, such as
# `--skip-auth-route=GET=^/health$`.
#
# What the application receives: `X-Forwarded-User`, `X-Forwarded-Email`,
# `X-Forwarded-Preferred-Username`, and `X-Forwarded-Groups` say who the
# visitor is. The first is the provider's user ID. The proxy removes any that
# the visitor sent.
#
# Forwarding headers: the proxy ignores `X-Forwarded-*` and `X-Real-IP` from
# callers, because the package tells it the address of the route. Its log then
# names the Gateway's or the Ingress controller's pod as the client. To log the
# visitor's address, set `--reverse-proxy=true` in `extraArgs` together with
# `--trusted-proxy-ip` for the addresses of those pods.
#
# Slow answers: when the application has not begun its answer after 30
# seconds, the proxy gives up and answers 502. For an application that takes
# longer, set for example `--upstream-timeout=5m` in `extraArgs`.
#
# Sessions are in the visitor's cookie, encrypted with `cookieSecret`. The
# pods keep nothing, and a new `cookieSecret` signs everyone out.
#
# Availability: one replica at `none`, two from `pod` up.
#
# Network policy: the proxy reaches the application and TCP 443 outside the
# cluster, where the provider is. A provider on another port, or inside the
# cluster, needs an entry in `networkPolicy.platformIntents`.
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
# Escape hatches: `extraArgs` takes every flag the package does not set, and
# `env` every other setting as `OAUTH2_PROXY_<NAME>`.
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
    network.intents.provider.egress = [
      {
        to = "world";
        ports = [
          {
            port = 443;
            protocol = "TCP";
          }
        ];
      }
    ];
  };

  # An application with an address of its own can be reached without a sign-in.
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
      type = lib.types.nonEmptyListOf (lib.types.strMatching "[^[:space:],@]+");
      example = [ "example.com" ];
      description = "Email domains whose accounts may sign in. `[ \"*\" ]` admits every account the provider lets in, which at a public provider is everyone.";
    };

    allowedGroups = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [ ];
      example = [ "finance" ];
      description = "Groups whose members may sign in. A visitor needs to be in one of them, and in one of `emailDomains`. The empty list asks for no group. The provider must send the groups in the claim `groups`, or in the one `--oidc-groups-claim` names.";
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

    env = kix.options.env;

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--skip-auth-route=GET=^/health$" ];
      description = "Flags appended after the package's. The build refuses a flag that an option or a dependency sets.";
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

        inherit (self.exposure) url;
        ownedBy = option: "the option `${option}` sets it.";

        # oauth2-proxy parses flags with pflag. A flag wins over the
        # OAUTH2_PROXY_ variable of the same setting.
        args = kix.mergeArgs {
          inherit scope;
          parser = "gnu";
          args = [
            {
              flags = [
                "--http-address=0.0.0.0:${toString httpPort}"
                "--metrics-address=0.0.0.0:${toString metricsPort}"
              ];
              reason = "the Service, the probes, and the scrape use these ports.";
            }
            {
              flags = [ "--upstream=${application}" ];
              reason = "it is the `upstream` dependency's address.";
            }
            {
              flags = [
                "--provider=oidc"
                "--oidc-issuer-url=${client.issuerUrl}"
              ];
              reason = "the `oidc` dependency names the provider.";
            }
            {
              flags = [ "--redirect-url=${url}/oauth2/callback" ];
              reason = "it follows the instance's route.";
            }
            {
              flags = [ "--scope=${lib.concatStringsSep " " config.oidc.scopes}" ];
              reason = ownedBy "oidc.scopes";
            }
            {
              flags = map (domain: "--email-domain=${domain}") config.emailDomains;
              reason = ownedBy "emailDomains";
            }
          ]
          ++ lib.optional (config.allowedGroups != [ ]) {
            flags = map (group: "--allowed-group=${group}") config.allowedGroups;
            reason = ownedBy "allowedGroups";
          }
          ++ [
            # Defaults that `extraArgs` may replace.
            "--code-challenge-method=S256"
            # The proxy's own default, `force`, asks the provider for the
            # visitor's consent at every sign-in.
            "--approval-prompt=auto"
            "--skip-provider-button=true"
            "--silence-ping-logging=true"
            # A browser keeps no Secure cookie from a plain HTTP address, so
            # the sign-in would never end there.
            "--cookie-secure=${lib.boolToString (lib.hasPrefix "https://" url)}"
          ];
        } config.extraArgs;

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            owned = [
              {
                vars = {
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
            ];
          } config.env
        );
      in
      {
        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
          extra.automountServiceAccountToken = false;
        };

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
              metadata.annotations =
                lib.optionalAttrs (client.credentials.out ? contentHash) {
                  "checksum/oidc-client" = client.credentials.out.contentHash;
                }
                // lib.optionalAttrs (cookie.out ? contentHash) {
                  "checksum/cookie-secret" = cookie.out.contentHash;
                };
              spec = {
                serviceAccountName = self.serviceAccount.out.name;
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
                    inherit args env;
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

        root = {
          resource = self.service;
          out.version = kix.image.version config.image;
          requires = [
            self.serviceAccount
            self.deployment
          ];
        };
      }
    )

    (kix.expose { service = "service"; })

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
