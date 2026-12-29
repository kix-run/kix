# envoy-gateway: one Gateway served by Envoy Gateway, with its own
# Envoy proxies and Service.
#
# Installs an EnvoyProxy and a Gateway, both named after the instance, and
# the network policy for the Gateway's proxies. The Gateway uses the
# GatewayClass of the envoy-gateway-controller instance and names the EnvoyProxy in
# `spec.infrastructure.parametersRef`, so each Gateway has its own proxy
# Deployment and Service, configured apart from every other Gateway's. With
# the optional `prometheus` dependency and `metrics.enabled`, it also adds
# a PodMonitor for the proxies and alerts.
#
# Dependencies:
#   envoyGateway (required)  the envoy-gateway-controller instance, which runs the
#                            controller and owns the GatewayClass.
#   gatewayApi (required)    the Gateway API CRDs, the role the gateway-api
#                            package claims. The Gateway is built from its
#                            `out.crds`.
#   clusterIssuer (optional) one cluster-issuer instance, or a list of them
#                            (`deps.clusterIssuer = [ ref... ]`). Each
#                            HTTPS listener that sets no
#                            `tls.certificateRefs` gets a Certificate from
#                            one of them, chosen by `listenerIssuers`.
#   prometheus (optional)    scrapes the proxies while `metrics.enabled`.
#
# Minimal instance, beside gateway-api and envoy-gateway-controller:
#
#   instances.envoy-gateway-system.gateway.package = packages.experimental.envoy-gateway;
#
# An instance lives in any namespace, and the controller starts the
# Gateway's proxies there. A cluster can run several instances, such as a
# public Gateway and a private one, each in a namespace of its own. Every
# instance answers the `gateway` alias by default, so with more than one,
# set `aliases = [ ]` on all but one and wire the packages that use those
# with `deps.gateway = ref.<namespace>.<instance>`.
#
# The controller creates the data plane. It starts an Envoy Deployment, a
# Service, a ServiceAccount, and a ConfigMap, all named after the Gateway,
# in this namespace (internal/infrastructure/kubernetes/proxy/resource.go),
# from the EnvoyProxy the Gateway names. The package grants the controller
# a Role here for that (`<instance>-envoy-gateway-infra`). Kix renders the
# EnvoyProxy: the Envoy image the envoy-gateway-controller instance pins,
# the replica count from the availability level, a topology spread and a
# PodDisruptionBudget when there is more than one replica, a rollout that
# starts no surge pod at `node` and `zone`, and a NodePort
# Service when `cluster.roles.loadBalancer.binding` is "absent" (the kind
# flavour sets that). `proxySpec` adds to it. The proxies run as uid 65532
# with every capability dropped, which the restricted Pod Security level
# admits. The Gateway is ready once the controller reports it Programmed,
# which needs an available proxy and, for a LoadBalancer Service, an
# address (internal/gatewayapi/status/gateway.go).
#
# Listener certificates: with a clusterIssuer dependency, the package
# writes a cert-manager Certificate `<instance>-<listener>` in this
# namespace for the `hostname` of every HTTPS listener that names no
# Secret, and the listener serves its Secret. The Gateway waits for the
# Certificate. An ACME issuer needs a dns01 solver, because the package
# does not route HTTP-01 challenges through the Gateway.
#
# Tenants: give each domain its own HTTPS listener and admit only that
# tenant's namespaces, with the Gateway API's own fields:
#   allowedRoutes.namespaces = {
#     from = "Selector";
#     selector.matchLabels."kubernetes.io/metadata.name" = "tenant-a";
#   };
# A route from another namespace then cannot attach to the listener.
#
# Policies: `clientTrafficPolicy`, `backendTrafficPolicy`, and
# `securityPolicy` are the specs of an Envoy Gateway ClientTrafficPolicy,
# BackendTrafficPolicy, and SecurityPolicy that the package targets at the
# Gateway. The first holds the TLS minimum version, whose X-Forwarded-For
# the Gateway believes, HTTP/2, and headers added to every response, such as
# Strict-Transport-Security. The second holds the time limits of a request
# to a backend, and the third a source-address allow-list. The package
# renders the first two unless they are `null`. By default, a request has no
# time limit but ends after an hour without data, and its headers must arrive
# within 60 seconds.
# `httpsClientTrafficPolicy` holds what differs on the HTTPS listeners, and
# `listenerClientTrafficPolicies` what differs on one listener. The package
# writes each merged over the wider ones, as a ClientTrafficPolicy of its
# own, because Envoy Gateway applies only one ClientTrafficPolicy to a
# listener. `httpsRedirect` answers every request
# on the HTTP listeners with a redirect to HTTPS, except on the listeners in
# `httpsRedirectExcept`, which serve plain HTTP. Access logs go to the
# proxies' stdout as JSON unless `proxySpec.telemetry.accessLog` says
# otherwise.
#
# The proxy Service: `proxySpec.provider.kubernetes.envoyService` sets its
# `type`, `labels`, and `annotations`, which is where a load balancer's
# address pool and pinned address go. Envoy Gateway sets
# `externalTrafficPolicy: Local` unless it is set there, so a node with no
# proxy drops the traffic a load balancer sends it; set `Cluster` where one
# node answers for the address, or run a proxy on every such node. With
# `type = "ClusterIP"`, the first of the Gateway's `addresses` becomes the
# Service's cluster IP (internal/infrastructure/kubernetes/proxy/resource_provider.go).
#
# Network policy: the clients in `clientSources`, by default every address
# outside the cluster and every pod, reach the proxies on their listener
# ports. The proxies reach every pod in
# the cluster, because HTTPRoutes name their backends at runtime, which
# includes the controller's xDS and Wasm ports. With `backendPods`,
# they reach only the cluster's DNS, those two ports of the controller, and
# the pods it lists. kix.expose admits the proxies to each exposed backend
# through `out.podSelector`.
#
# `out` (the gateway contract, kix.contracts.gateway):
#   out.gatewayRef    the Gateway, the parentRef of every HTTPRoute
#                     kix.expose renders.
#   out.listeners     the rendered listeners, from which kix.expose picks a
#                     route's URL scheme and port.
#   out.podSelector, out.podNamespace
#                     the proxy pods of the Gateway, for the policy
#                     kix.expose writes so they can reach each backend.
#   out.public        false when the proxy Service is a ClusterIP, so the
#                     Gateway cannot be reached from outside the cluster,
#                     and true otherwise.
#   out.backendPods   the pods the proxies can reach, from which kix.expose
#                     refuses a route the proxies cannot serve, or null when
#                     no policy limits them.
#   out.version       the Envoy Gateway version the controller runs.
#   out.crds.<Kind>   the envoy-gateway-controller instance's CRD handles for Envoy
#                     Gateway's policy kinds.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, a
# PrometheusRule selects the PodMonitor's series.
#   EnvoyProxyDown (critical)         no proxy of the Gateway answers a
#                                     scrape, so the Gateway serves nothing.
#   EnvoyProxyControlPlaneLost        a proxy has lost its xDS connection to
#   (warning)                         the controller for 10 minutes.
# Fewer ready replicas than desired is left to prometheus-default-rules,
# and request errors and latency to the site's own objectives. The
# controller's alerts are the envoy-gateway-controller package's.
#
# Escape hatches: `proxySpec` (the EnvoyProxy spec), `clientTrafficPolicy`,
# `httpsClientTrafficPolicy`, `listenerClientTrafficPolicies`,
# `backendTrafficPolicy`, and `securityPolicy` (the policies' specs), `listeners` and `addresses` (the Gateway's), the
# CRD handles on `out.crds`, and the instance's `partsOverlays`.
#
# Limits: under network policy, the proxies reach only pods in the
# cluster. A Backend with an FQDN or IP outside the cluster, and an
# external authorization or OIDC server, need a policy written outside Kix.
# A pod in the cluster reaches the proxies only if its own egress allows
# it, because the graph does not show which pods call the Gateway.
# `proxySpec.mergeGateways` is refused: it is a setting of a whole
# GatewayClass, and each instance runs its own proxies. The proxy
# Deployment, Service, ServiceAccount, and ConfigMap take the instance's
# name, so no other object of those kinds in the namespace may have it.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  # The proxy's stats port (internal/xds/bootstrap/bootstrap.go).
  proxyStatsPort = 19001;

  gatewayListeners = import ./listeners.nix { inherit lib; };

  # Options of earlier releases of this package, when it also named the
  # controller, which Helm installed outside Kix.
  removedOptions = {
    controllerName = "Remove `controllerName` and add an `envoy-gateway-controller` instance, or set `package` to another Gateway API package such as `packages.experimental.traefik`.";
    proxyNamespace = "Remove `proxyNamespace`. Envoy proxy pods always run in this instance's namespace.";
    gatewayClassName = "Remove `gatewayClassName`. The Gateway uses the `GatewayClass` created by `envoy-gateway-controller`.";
    gatewayName = "Remove `gatewayName`. The Gateway always uses the instance name.";
  };
in
{
  meta = {
    name = "envoy-gateway";
    warnings.loadBalancerUnverified.description = "The Gateway gets a LoadBalancer Service while `cluster.roles.loadBalancer.binding` is unset";
    description = "A Gateway served by Envoy Gateway, with its own Envoy proxies and Service";
    owner = "platform";
    defaultAliases = [ "gateway" ];
    # One Gateway accepts HTTPRoutes from every namespace, so consumers in
    # any namespace find it by name.
    scope = "cluster";
  };

  assertions =
    { config, ... }:
    lib.mapAttrsToList (option: fix: {
      assertion = config.${option} == null;
      id = "K5531";
      inherit option fix;
      message = "option '${option}' was removed. envoy-gateway now creates a Gateway managed by the envoy-gateway-controller package.";
    }) removedOptions;

  deps.envoyGateway.instanceOf = {
    package = "experimental.envoy-gateway-controller";
    reads = [
      "crds.EnvoyProxy"
      "controlPlane"
      "gatewayClassName"
      "infraManagerRules"
      "proxyImage"
      "proxyLabels"
      "serviceAccount"
    ];
    otherwise = "If another instance answers `envoyGateway`, remove that alias from it. If Envoy Gateway is installed outside Kix, replace this `envoy-gateway` instance with a `kix.mkImport { out.gatewayRef = { name = \"<gateway>\"; namespace = \"<namespace>\"; }; }` instance with `aliases = [ \"gateway\" ];`.";
  };

  options = {
    listeners = lib.mkOption {
      type = lib.types.listOf gatewayListeners.type;
      default = gatewayListeners.defaults;
      description = ''
        Gateway API v1 `Listener` entries for the Gateway's `spec.listeners`,
        with the upstream field names. An HTTPS listener with no
        `tls.certificateRefs` is a placeholder and is not rendered.

        For listener ports below 1024, Envoy binds to container port
        `port + 10000` (for example, port 80 maps to 10080) unless
        `proxySpec.provider.kubernetes.useListenerPortAsContainerPort` is
        `true`. When network policy is enabled, the package allows incoming
        client traffic to those container ports.
        kix.expose reads the rendered listeners: `protocol`, `hostname`,
        `port`, and `allowedRoutes.namespaces.from` decide whether an
        HTTPRoute can attach and which URL scheme and port it gets.
      '';
    };

    addresses = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            type = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "`IPAddress` (the Gateway API default), `Hostname`, or an implementation-specific type.";
            };
            value = lib.mkOption {
              type = lib.types.str;
              description = "Address value, such as an IP address for `IPAddress` or a DNS name for `Hostname`.";
            };
          };
        }
      );
      default = [ ];
      example = [
        {
          type = "IPAddress";
          value = "192.0.2.10";
        }
      ];
      description = "Addresses to request on the Gateway (`spec.addresses`), such as a static IP for the proxy `LoadBalancer` Service.";
    };

    proxySpec = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = lib.literalExpression ''
        {
          provider.kubernetes.envoyService.annotations."service.beta.kubernetes.io/aws-load-balancer-type" = "nlb";
          logging.level.default = "info";
        }
      '';
      description = ''
        EnvoyProxy `spec` fields (`gateway.envoyproxy.io/v1alpha1`) merged
        into this Gateway's `EnvoyProxy` resource.

        By default, the package sets `provider.type = "Kubernetes"`, the
        Envoy image from `envoy-gateway-controller` (`operandImages.envoy`), the
        replica count from the cluster's availability level
        (`provider.kubernetes.envoyDeployment.replicas`), pod topology spread
        constraints and a `PodDisruptionBudget` when running multiple
        replicas, a `RollingUpdate` strategy with `maxSurge = 0` and
        `maxUnavailable = 1` when running multiple replicas at availability
        `"node"` or `"zone"` (unless you set
        `provider.kubernetes.envoyDeployment.strategy`, which must not allow
        surge pods; `[K1335]`), and the
        proxy Service type (`NodePort` when
        `cluster.roles.loadBalancer.binding = "absent"`, or `LoadBalancer`
        otherwise).

        You can override the replica count, Service type, and other
        `EnvoyProxy` fields here. Kix rejects overrides to `provider.type`
        (must be `"Kubernetes"`),
        `provider.kubernetes.envoyDeployment.container.image` (set
        `operandImages.envoy` on `envoy-gateway-controller` instead),
        `provider.kubernetes.envoyDeployment.pod.topologySpreadConstraints`,
        and `mergeGateways`. At `"node"` and `"zone"`,
        `provider.kubernetes.envoyDeployment.patch` also cannot modify the
        Deployment's `spec.replicas`, `spec.strategy`, or pod
        `topologySpreadConstraints`, `affinity`, `nodeName`, or
        `schedulerName`; configure the typed `envoyDeployment` fields instead.
      '';
    };

    listenerIssuers = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        example-com = "letsencrypt-example-com";
      };
      description = ''
        Map of HTTPS listener name to `ClusterIssuer` name for automatic TLS
        certificates. Each value must match a `cluster-issuer` instance wired
        to `clusterIssuer`. When only one issuer is wired, HTTPS listeners
        omitted here use it automatically.

        When a `clusterIssuer` dependency is present, the package creates a
        cert-manager `Certificate` for each HTTPS listener without
        `tls.certificateRefs` (using the listener's `hostname`) and attaches
        the generated `Secret` to the listener.
      '';
    };

    clientTrafficPolicy = lib.mkOption {
      type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
      default = { };
      example = lib.literalExpression ''
        {
          clientIPDetection.xForwardedFor.trustedCIDRs = [ "192.0.2.0/24" ];
          tls.minVersion = "1.3";
          headers.lateResponseHeaders.set = [
            {
              name = "Strict-Transport-Security";
              value = "max-age=31536000; includeSubDomains";
            }
          ];
        }
      '';
      description = ''
        Envoy Gateway `ClientTrafficPolicy` `spec` fields
        (`gateway.envoyproxy.io/v1alpha1`) configuring how the proxies handle
        client connections across all listeners. The package creates a
        `ClientTrafficPolicy` attached to this `Gateway`, with the fields set
        here on top of its default. Kix rejects `targetRef`, `targetRefs`, and
        `targetSelectors`.

        Set `null` if you created a `ClientTrafficPolicy` for the whole
        Gateway yourself. The package then creates none, because Envoy Gateway
        accepts only one.

        By default, two time limits apply. The headers of a request must arrive
        within 60 seconds (`timeout.http.requestHeadersReceivedTimeout`), and a
        request ends after 1 hour without data in either direction
        (`timeout.http.streamIdleTimeout`). `"0s"` removes a limit. An hour
        leaves room for a request that is silent while the application works,
        and is what Envoy Gateway itself uses beside a request timeout of up to
        an hour. With `null`, set both in your own policy: without
        `streamIdleTimeout`, a request without data never ends.

        A `ClientTrafficPolicy` that you create for one listener replaces this
        one there. Set `streamIdleTimeout` there too, or use
        `listenerClientTrafficPolicies`, which keeps the settings of this one.

        Common settings: `clientIPDetection.xForwardedFor.trustedCIDRs` lists
        upstream proxy or CDN IP ranges whose `X-Forwarded-For` header the
        Gateway trusts; `tls.minVersion` sets the minimum TLS version (defaults
        to `"1.2"`); `tls.alpnProtocols = [ "http/1.1" ]` disables HTTP/2; and
        `headers.lateResponseHeaders` adds response headers across all routes on
        the Gateway.

        While `trustedCIDRs` is set, Envoy passes on the `X-Forwarded-Proto`
        header that a client sends, also from addresses outside those ranges,
        so a client can make a plain HTTP request look like an HTTPS one to
        the application. To prevent that, set the header to `http` here
        (`headers.earlyRequestHeaders.set`) and to `https` in
        `httpsClientTrafficPolicy`.

        With `path.escapedSlashesAction = "KeepUnchanged"` or
        `path.disableMergeSlashes = true`, a route or policy that closes or
        protects `/admin` no longer covers `/%2Fadmin` or `//admin`, which
        many applications serve as `/admin`.
      '';
    };

    httpsClientTrafficPolicy = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = lib.literalExpression ''
        {
          headers.earlyRequestHeaders.set = [
            {
              name = "X-Forwarded-Proto";
              value = "https";
            }
          ];
        }
      '';
      description = ''
        `ClientTrafficPolicy` `spec` fields that differ on the Gateway's HTTPS
        listeners. When non-empty, the package creates a second
        `ClientTrafficPolicy`, `<instance>-https`, attached to every active
        HTTPS listener. Envoy Gateway applies only that policy to those
        listeners, so Kix fills it with the settings of `clientTrafficPolicy`
        and puts the fields set here on top. Set only the differences.

        Header changes under `headers.earlyRequestHeaders` and
        `headers.lateResponseHeaders` are combined: the HTTPS listeners keep
        every header change of `clientTrafficPolicy`, except for the headers
        named here. Any other list set here, such as `tls.ciphers` or
        `trustedCIDRs`, replaces the list in `clientTrafficPolicy`.

        Kix rejects `targetRef`, `targetRefs`, and `targetSelectors`, and
        fails evaluation when the Gateway has no active HTTPS listener.
      '';
    };

    listenerClientTrafficPolicies = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
      example = lib.literalExpression ''
        {
          admin.tls.clientValidation.caCertificateRefs = [ { name = "admin-client-ca"; } ];
          files.path.disableMergeSlashes = true;
        }
      '';
      description = ''
        `ClientTrafficPolicy` `spec` fields that differ on one listener, by
        listener name. For each listener named here, the package creates a
        `ClientTrafficPolicy`, `<instance>-listener-<listener>`. Envoy
        Gateway applies only that policy to the listener, so Kix fills it
        with the settings of `clientTrafficPolicy` and, on an HTTPS
        listener, of `httpsClientTrafficPolicy`, and puts the fields set here
        on top. Set only the differences. Header changes and other lists are
        combined as in `httpsClientTrafficPolicy`.

        For settings that only one host needs, give the host an HTTPS
        listener with its own `hostname` in `listeners`. Of the HTTPS
        listeners on a port, Envoy uses the one with the most specific
        hostname that matches.

        Kix rejects `targetRef`, `targetRefs`, and `targetSelectors`. It
        also fails evaluation when a name is not an active listener, or is an
        HTTP listener that shares its port with another HTTP listener,
        because Envoy Gateway refuses a policy for only one of those.
      '';
    };

    backendTrafficPolicy = lib.mkOption {
      type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
      default = { };
      example = lib.literalExpression ''
        {
          timeout.http = {
            requestTimeout = "30s";
            streamIdleTimeout = "60s";
          };
        }
      '';
      description = ''
        Envoy Gateway `BackendTrafficPolicy` `spec` fields
        (`gateway.envoyproxy.io/v1alpha1`) applied to every route on this
        `Gateway` unless overridden by a route-level policy, such as time
        limits, retries, and load balancing. The package creates a
        `BackendTrafficPolicy` attached to this `Gateway`, with the fields set
        here on top of its default. Kix rejects `targetRef`, `targetRefs`, and
        `targetSelectors`.

        Set `null` if you created a `BackendTrafficPolicy` for the whole
        Gateway yourself. The package then creates none, because Envoy Gateway
        accepts only one.

        By default, a request has no time limit, so slow answers and long
        downloads complete. To set one, use `timeout.http.requestTimeout`,
        such as `"30s"`. Envoy counts from the moment it has the whole request
        until it has received the whole answer from the application. A request
        timeout on a route (`timeouts.request`) takes precedence.

        `timeout.http.streamIdleTimeout` ends a request once no data has
        passed in either direction for that long. Here it takes precedence
        over the value in `clientTrafficPolicy`, which is 1 hour by default.

        A `BackendTrafficPolicy` that you create for one route or listener
        replaces this one there, and Envoy's own limit of 15 seconds applies
        again. Set `requestTimeout` in it too. In a policy for a route, you can
        set `mergeType` instead, which keeps the settings of this one.
      '';
    };

    securityPolicy = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = lib.literalExpression ''
        {
          authorization = {
            defaultAction = "Deny";
            rules = [
              {
                action = "Allow";
                principal.clientCIDRs = [ "10.0.0.0/8" ];
              }
            ];
          };
        }
      '';
      description = ''
        Envoy Gateway `SecurityPolicy` `spec` fields
        (`gateway.envoyproxy.io/v1alpha1`) applied to every route on this
        `Gateway` unless overridden by a route-level policy. When non-empty,
        the package creates a `SecurityPolicy` attached to this `Gateway`. Kix
        rejects `targetRef`, `targetRefs`, and `targetSelectors`.

        Use `authorization` with `principal.clientCIDRs` to restrict access by
        client IP range. Envoy Gateway evaluates the connection's source IP, or
        the client IP extracted via `clientTrafficPolicy.clientIPDetection`
        from a trusted proxy.
      '';
    };

    httpsRedirect = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Redirect all requests on the Gateway's HTTP listeners to HTTPS with
        the status code in `httpsRedirectStatusCode`. The package attaches a
        redirect `HTTPRoute` to each HTTP listener and sets
        `allowedRoutes.namespaces.from = "Same"` on HTTP listeners so routes
        from other namespaces attach only to HTTPS listeners. Requires at
        least one HTTP listener and one active HTTPS listener.
        `httpsRedirectExcept` leaves listeners out.
      '';
    };

    httpsRedirectStatusCode = lib.mkOption {
      # The values the CRD allows for `requestRedirect.statusCode`.
      type = lib.types.enum [
        301
        302
        303
        307
        308
      ];
      default = 301;
      example = 308;
      description = ''
        HTTP status code of the `httpsRedirect` answer. After a `301` or
        `302`, many clients repeat a `POST` request as a `GET` without its
        body. After a `308` (permanent) or `307` (temporary), a client
        repeats the request with the same method and body. Browsers can
        remember a `301` or `308` and then go to HTTPS directly.
      '';
    };

    httpsRedirectExcept = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "devices" ];
      description = ''
        Names of HTTP listeners that `httpsRedirect` leaves out, for clients
        that support only plain HTTP. These listeners keep the
        `allowedRoutes` set in `listeners` and serve the routes that attach
        to them. A listener can share port 80 with a redirected one when the
        two have different `hostname` values: Envoy uses the listener with
        the most specific hostname that matches the request.

        Give each of these listeners a `hostname` that no HTTPS listener
        matches. A route from `kix.expose` attaches to every listener that
        accepts its host. A listener without a `hostname`, also one on
        another port, therefore serves every application on the Gateway over
        plain HTTP, as far as its `allowedRoutes` admits them.

        Requests on these listeners are not encrypted, and
        `clientTrafficPolicy.tls.clientValidation` does not check them for a
        client certificate. `securityPolicy` and the header settings of
        `clientTrafficPolicy` do apply. Applications receive
        `X-Forwarded-Proto: http`, but with `trustedCIDRs` a client can forge
        that header unless you set it (see `clientTrafficPolicy`).

        Kix fails evaluation when a name is not an HTTP listener in
        `listeners`, when `httpsRedirect` is `false`, or when the list leaves
        no HTTP listener to redirect.
      '';
    };

    clientSources = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "world"
          "all-pods"
        ]
      );
      default = [
        "world"
        "all-pods"
      ];
      example = [ "all-pods" ];
      description = ''
        Traffic sources that the network policy allows to reach the proxies'
        listener ports: `"world"` allows external IP addresses outside the
        cluster, and `"all-pods"` allows all pods and cluster nodes. Omit
        `"world"` (for example, `[ "all-pods" ]`) on an internal Gateway. Any
        `securityPolicy` IP allowlist runs after the network policy.

        Clients need `"world"` when they reach the Gateway through a router
        that rewrites their source to an address other than a pod or node
        IP, as some VPN subnet routers do.
      '';
    };

    backendPods = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.listOf (
          lib.types.coercedTo lib.types.str (namespace: { inherit namespace; }) (
            lib.types.submodule {
              options = {
                namespace = lib.mkOption {
                  type = lib.types.str;
                  description = "Namespace of the pods.";
                };
                podSelector = lib.mkOption {
                  type = lib.types.attrsOf lib.types.str;
                  default = { };
                  description = "Labels a pod must have. `{ }` selects every pod in the namespace.";
                };
                ports = lib.mkOption {
                  type = lib.types.listOf lib.types.port;
                  default = [ ];
                  description = "TCP ports of the pods: the `targetPort` of a Service, which can differ from its `port`. `[ ]` allows every port and protocol.";
                };
              };
            }
          )
        )
      );
      default = null;
      example = [
        "shop"
        {
          namespace = "blog";
          podSelector.app = "web";
          ports = [ 8080 ];
        }
      ];
      description = ''
        Pods the network policy allows the proxies to reach.
        An entry is the name of a namespace, for all its pods, or
        `{ namespace; podSelector; ports; }`, for the pods with those labels
        on those TCP ports. With a list, the proxies reach only those pods,
        the cluster's DNS, and the Envoy Gateway controller. When `null`, they
        reach every pod in the cluster.

        List the namespace of every Service that a route on this Gateway
        names, and of every other in-cluster Service the proxies call, such as
        an external authorization server, a rate limit service, or a telemetry
        collector. The Gateway's own namespace is not included unless you
        list it. `kix.expose` fails evaluation for an application that no
        entry covers. Kix does not check other routes, and a request to a
        backend that no entry covers fails.

        This option has no effect when the cluster does not enforce egress
        network policy.
      '';
    };

    metrics = kix.options.monitor;
  }
  // lib.mapAttrs (
    _: fix:
    lib.mkOption {
      type = lib.types.unspecified;
      default = null;
      visible = false;
      description = "Removed. ${fix}";
    }
  ) removedOptions;

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        envoyGateway ? null,
        gatewayApi ? null,
        clusterIssuer ? null,
        prometheus ? null,
        ...
      }:
      let
        netpol = scope.networkPolicyEnforcer.netpol;

        # Without an instance, the refusal carries the change record's id,
        # because every cluster that used this package before the
        # controller moved out of it arrives here.
        controller =
          let
            out = envoyGateway.out or { };
          in
          if envoyGateway == null then
            scope.fail {
              id = "K5531";
              dependency = "envoyGateway";
              message = "this envoy-gateway instance requires the Envoy Gateway controller, but no envoy-gateway-controller instance in the cluster provides it. envoy-gateway creates a Gateway, while envoy-gateway-controller deploys the controller and GatewayClass.";
              fix = "Add `instances.envoy-gateway-system.envoy-gateway-controller.package = packages.experimental.envoy-gateway-controller;`.";
            }
          else
          # A controller that does not watch this namespace never sees
          # the Gateway, which then never becomes Programmed.
          if out.watchNamespaces or null != null && !(builtins.elem ns out.watchNamespaces) then
            scope.fail {
              dependency = "envoyGateway";
              message = "this envoy-gateway instance is in namespace '${ns}', which the envoy-gateway-controller instance does not watch (its `watchNamespaces` is ${builtins.toJSON out.watchNamespaces}). The controller would never see this Gateway.";
              fix = "Add \"${ns}\" to `watchNamespaces` on the envoy-gateway-controller instance.";
            }
          else
            out;

        # The wired issuers, by ClusterIssuer name. deps.clusterIssuer takes
        # one instance or a list.
        issuers =
          let
            wired =
              if clusterIssuer == null then
                [ ]
              else if builtins.isList clusterIssuer then
                clusterIssuer
              else
                [ clusterIssuer ];
            nameOf =
              issuer:
              if (issuer.out or { }) ? mkCertificate && (issuer.out or { }) ? name then
                builtins.unsafeDiscardStringContext issuer.out.name
              else
                scope.fail {
                  dependency = "clusterIssuer";
                  message = "the 'clusterIssuer' dependency does not provide `out.mkCertificate` (for example, because it uses `kix.mkImport`), so `envoy-gateway` cannot create listener `Certificate` resources from it.";
                  fix = "Use `packages.experimental.cluster-issuer` for `clusterIssuer`, or set `tls.certificateRefs` on every HTTPS listener and remove `deps.clusterIssuer`.";
                };
          in
          lib.listToAttrs (map (issuer: lib.nameValuePair (nameOf issuer) issuer) wired);
        issuerNames = builtins.attrNames issuers;

        needsCertificate =
          l:
          l.protocol == "HTTPS"
          && (l.tls == null || l.tls.certificateRefs == null || l.tls.certificateRefs == [ ]);
        certificateName = l: "${name}-${l.name}";

        # The issuer of a listener's certificate, or the reason it has none.
        issuerFor =
          l:
          let
            chosen = config.listenerIssuers.${l.name} or null;
            wildcard = lib.hasPrefix "*." l.hostname;
            issuer = if chosen != null then issuers.${chosen} or null else issuers.${builtins.head issuerNames};
          in
          if l.hostname == null then
            {
              error = "HTTPS listener \"${l.name}\" has no `hostname`, so Kix cannot request a TLS certificate for it. Set `hostname` on the listener, or set `tls.certificateRefs` to an existing TLS Secret.";
            }
          else if chosen == null && builtins.length issuerNames != 1 then
            {
              error = "HTTPS listener \"${l.name}\" needs a certificate, but ${toString (builtins.length issuerNames)} ClusterIssuers are wired (${lib.concatStringsSep ", " issuerNames}) and none is selected for this listener. Set `listenerIssuers.${l.name}` to one of them.";
            }
          else if issuer == null then
            {
              error = "`listenerIssuers.${l.name}` is set to \"${chosen}\", which is not in `deps.clusterIssuer` (wired issuers: ${
                if issuerNames == [ ] then "none" else lib.concatStringsSep ", " issuerNames
              }). Add that `cluster-issuer` instance to `deps.clusterIssuer`, or change `listenerIssuers` to a wired issuer.";
            }
          else if issuer.out.needsHttp01 or false then
            {
              error = "HTTPS listener \"${l.name}\" uses ClusterIssuer \"${issuer.out.name}\", which is an ACME issuer without a `dns01` solver. `envoy-gateway` does not route ACME HTTP-01 challenges through the Gateway${lib.optionalString wildcard ", and a wildcard name such as \"${l.hostname}\" cannot be issued that way"}. Switch to a ClusterIssuer with a `dns01` solver, or set `tls.certificateRefs` to an existing TLS Secret.";
            }
          else
            { inherit issuer; };

        certificateListeners =
          if issuers == { } then [ ] else builtins.filter needsCertificate config.listeners;
        unknownListenerIssuers = builtins.filter (
          n: !(builtins.any (l: l.name == n) certificateListeners)
        ) (builtins.attrNames config.listenerIssuers);
        certificateErrors =
          lib.concatMap (
            l:
            let
              found = issuerFor l;
            in
            lib.optional (found ? error) found.error
          ) certificateListeners
          ++ map (
            n:
            "`listenerIssuers.${n}` does not match an HTTPS listener that needs a managed certificate (matching listeners: ${
              if certificateListeners == [ ] then
                "none"
              else
                lib.concatMapStringsSep ", " (l: l.name) certificateListeners
            }). Remove that entry from `listenerIssuers`, or ensure the listener uses `protocol = \"HTTPS\"` without `tls.certificateRefs` and that `clusterIssuer` is wired."
          ) unknownListenerIssuers;

        # Listeners with the certificate filled in, and, with httpsRedirect,
        # the redirected HTTP ones closed to routes of other namespaces.
        withCertificate =
          l:
          if issuers != { } && needsCertificate l then
            l
            // {
              tls = (if l.tls == null then { } else l.tls) // {
                mode = "Terminate";
                certificateRefs = [
                  {
                    group = "";
                    kind = "Secret";
                    name = self.certificates.${l.name}.out.name;
                  }
                ];
              };
            }
          else
            l;
        redirects =
          l:
          config.httpsRedirect && l.protocol == "HTTP" && !(builtins.elem l.name config.httpsRedirectExcept);
        withRedirect = l: if redirects l then l // { allowedRoutes.namespaces.from = "Same"; } else l;
        # Raised by whichever of the listeners and the Certificates is read
        # first.
        certificatesChecked =
          if certificateErrors == [ ] then
            true
          else
            scope.fail (
              map (message: {
                option = "listeners";
                inherit message;
              }) certificateErrors
            );
        activeListeners = builtins.seq certificatesChecked gatewayListeners.active (
          map (l: withRedirect (withCertificate l)) config.listeners
        );
        httpListeners = builtins.filter (l: l.protocol == "HTTP") activeListeners;
        httpsListeners = builtins.filter (l: l.protocol == "HTTPS") activeListeners;
        hasHttps = httpsListeners != [ ];
        redirectedListeners = builtins.filter redirects activeListeners;
        unknownExcepted = lib.subtractLists (map (l: l.name) httpListeners) config.httpsRedirectExcept;

        # A policy's spec, with the target the package owns.
        policySpec =
          what: spec:
          kix.mergeGuarded
            {
              inherit scope;
              option = what;
              locked = [
                "targetRef"
                "targetRefs"
                "targetSelectors"
              ];
            }
            {
              targetRefs = [
                {
                  group = "gateway.networking.k8s.io";
                  kind = "Gateway";
                  inherit name;
                }
              ];
            }
            spec;

        # Envoy ends a request after 15 seconds when no policy or route sets a
        # limit, which cuts slow answers and long downloads.
        backendTraffic = policySpec "backendTrafficPolicy" (
          lib.recursiveUpdate { timeout.http.requestTimeout = "0s"; } config.backendTrafficPolicy
        );

        # Envoy Gateway turns the limit on silence off together with the one on
        # the request, unless a policy sets it (idleTimeout in
        # internal/xds/translator/route.go). It is set here and not in the
        # BackendTrafficPolicy, whose value would win over a cluster's own
        # `streamIdleTimeout` in `clientTrafficPolicy`. The policies of single
        # listeners start from these settings, also when the Gateway's own
        # policy is `null`.
        gatewayClientTraffic = policySpec "clientTrafficPolicy" (
          lib.recursiveUpdate {
            timeout.http = {
              requestHeadersReceivedTimeout = "60s";
              streamIdleTimeout = "1h";
            };
          } (lib.defaultTo { } config.clientTrafficPolicy)
        );

        # Combine two sets of header changes (an Envoy Gateway
        # HTTPHeaderFilter). A header that `overrides` names loses its changes
        # in `base`, whatever the list or the case of the name, because Envoy
        # Gateway keeps the first change it finds for a header and compares
        # names without case (translateHeaderModifier in
        # internal/gatewayapi/clienttrafficpolicy.go).
        mergeHeaderChanges =
          base: overrides:
          let
            headerOf =
              change:
              let
                header =
                  if builtins.isString change then
                    change
                  else
                    change.name or change.write.header.name or change.remove or null;
              in
              if header == null then null else lib.toLower header;
            overridden = builtins.filter (h: h != null) (
              map headerOf (lib.concatLists (builtins.attrValues overrides))
            );
            kept = lib.mapAttrs (
              _: builtins.filter (change: !(builtins.elem (headerOf change) overridden))
            ) base;
          in
          lib.filterAttrs (_: changes: changes != [ ]) (
            lib.zipAttrsWith (_: lib.concatLists) [
              kept
              overrides
            ]
          );

        # Put the ClientTrafficPolicy settings `overrides` on top of `base`.
        mergeClientTraffic =
          base: overrides:
          let
            merged = lib.recursiveUpdate base overrides;
            headerChanges = lib.genAttrs [
              "earlyRequestHeaders"
              "lateResponseHeaders"
            ] (field: mergeHeaderChanges (base.headers.${field} or { }) (overrides.headers.${field} or { }));
          in
          merged
          // lib.optionalAttrs (merged ? headers) {
            headers = merged.headers // builtins.intersectAttrs merged.headers headerChanges;
          };

        # Return the whole policy of `listeners`: the Gateway's settings with
        # each of `overrides` on top, in order. Envoy Gateway applies the
        # policy with the listener's `sectionName` and ignores the Gateway's
        # (ProcessClientTrafficPolicies in the same file).
        listenerClientTrafficSpec =
          listeners: overrides:
          lib.foldl' mergeClientTraffic gatewayClientTraffic overrides
          // {
            targetRefs = lib.concatMap (
              target: map (l: target // { sectionName = l.name; }) listeners
            ) gatewayClientTraffic.targetRefs;
          };
        httpsClientTraffic = policySpec "httpsClientTrafficPolicy" config.httpsClientTrafficPolicy;

        # Envoy Gateway refuses the second policy that names a listener, so
        # `httpsClientTrafficPolicy` leaves out the listeners that have a
        # policy of their own, which holds its settings too.
        hasOwnClientTraffic = l: config.listenerClientTrafficPolicies ? ${l.name};
        sharedHttpsListeners = builtins.filter (l: !(hasOwnClientTraffic l)) httpsListeners;

        listenerClientTrafficProblems =
          let
            option = n: "listenerClientTrafficPolicies.${n}";
            unknown = lib.subtractLists (map (l: l.name) activeListeners) (
              builtins.attrNames config.listenerClientTrafficPolicies
            );
            # The other HTTP listeners on the same container port. Envoy
            # serves them all with one connection manager, which holds these
            # settings (validatePortOverlapForClientTrafficPolicy in the same
            # file).
            sharingPort =
              l:
              builtins.filter (o: o.name != l.name && containerPort o.port == containerPort l.port) httpListeners;
            withPort = l: "\"${l.name}\" (port ${toString l.port})";
          in
          map (n: {
            option = option n;
            message = "`${option n}` is set, but this Gateway has no active listener named \"${n}\". Its active listeners: ${
              lib.concatMapStringsSep ", " (l: l.name) activeListeners
            }. Kix omits HTTPS listeners that have neither `tls.certificateRefs` nor a `clusterIssuer` dependency.";
            fix = "Correct the name, remove `${option n}`, or, for an HTTPS listener that Kix omits, configure its certificate (`tls.certificateRefs` or `deps.clusterIssuer`).";
          }) unknown
          ++ map (l: {
            option = option l.name;
            message = "`${option l.name}` is set, but HTTP listener ${withPort l} shares its port on the Envoy proxies with ${
              lib.concatMapStringsSep ", " withPort (sharingPort l)
            }. Envoy Gateway refuses a ClientTrafficPolicy for only one of the HTTP listeners on a port.";
            fix = "Move these settings to `clientTrafficPolicy`, which applies to every listener, and remove `${option l.name}`, or give listener \"${l.name}\" another port.";
          }) (builtins.filter (l: hasOwnClientTraffic l && sharingPort l != [ ]) httpListeners);
        # Envoy runs unprivileged, so the controller moves a listener port
        # below 1024 up by 10000, unless proxySpec sets
        # useListenerPortAsContainerPort (servicePortToContainerPort in
        # internal/gatewayapi/listener.go).
        listenerPortIsContainerPort =
          proxyMerged.provider.kubernetes.useListenerPortAsContainerPort or false;
        containerPort = port: if port < 1024 && !listenerPortIsContainerPort then port + 10000 else port;
        frontDoorPorts = lib.unique (
          map (l: {
            port = containerPort l.port;
            protocol = if l.protocol == "UDP" then "UDP" else "TCP";
          }) activeListeners
        );

        loadBalancerBinding = ((clusterConfig.cluster.roles or { }).loadBalancer or { }).binding or null;
        loadBalancerAbsent = loadBalancerBinding == "absent";
        proxyBase = {
          provider = {
            type = "Kubernetes";
            kubernetes = {
              envoyDeployment = {
                replicas = kix.availability.pick availability {
                  none = 1;
                  pod = 2;
                  node = 2;
                  zone = 2;
                };
                container.image = controller.proxyImage;
              };
              envoyService.type = if loadBalancerAbsent then "NodePort" else "LoadBalancer";
            };
          };
        };
        # The Kubernetes provider is the only one that runs proxies in a
        # cluster, and the controller's roles and the policies assume it.
        proxyProviderType = config.proxySpec.provider.type or "Kubernetes";
        proxyMerged =
          if proxyProviderType != "Kubernetes" then
            scope.fail {
              option = "proxySpec.provider.type";
              message = "proxySpec.provider.type is \"${toString proxyProviderType}\", which this package does not support. Envoy Gateway only deploys in-cluster proxy pods when provider.type is \"Kubernetes\".";
              fix = "Remove proxySpec.provider.type (it defaults to \"Kubernetes\").";
            }
          else if config.proxySpec ? mergeGateways then
            scope.fail {
              id = "K5531";
              option = "proxySpec.mergeGateways";
              message = "proxySpec.mergeGateways is not supported on envoy-gateway. Each envoy-gateway instance creates its own Envoy proxies, Service, and network policies for a single Gateway instead of sharing one proxy Deployment across the GatewayClass.";
              fix = "Remove proxySpec.mergeGateways.";
            }
          else
            kix.mergeGuarded {
              inherit scope;
              option = "proxySpec";
              locked = [
                "provider.kubernetes.envoyDeployment.container.image"
                "provider.kubernetes.envoyDeployment.pod.topologySpreadConstraints"
              ];
            } proxyBase config.proxySpec;
        proxyReplicas = proxyMerged.provider.kubernetes.envoyDeployment.replicas or 1;
        proxyServiceType = proxyMerged.provider.kubernetes.envoyService.type or "LoadBalancer";

        # The pods of this Gateway (internal/gatewayapi/helpers.go).
        proxySelector = controller.proxyLabels // {
          "gateway.envoyproxy.io/owning-gateway-name" = name;
          "gateway.envoyproxy.io/owning-gateway-namespace" = ns;
        };

        # At `node` and `zone` the hard spread leaves a surge pod no node or
        # zone to run on, so the rollout replaces one pod at a time, as Kix
        # does for the Deployments it renders. A strategy the user sets in
        # proxySpec replaces this one.
        userStrategy = (proxyMerged.provider.kubernetes.envoyDeployment or { }) ? strategy;
        noSurge = kix.availability.atLeast "node" availability && !userStrategy;

        proxySpread = lib.optionalAttrs (proxyReplicas > 1) {
          provider.kubernetes = {
            envoyDeployment = {
              pod.topologySpreadConstraints = kix.availability.spreadConstraints {
                level = availability;
                selector = proxySelector;
                topology = clusterConfig.cluster.topology;
                kind = "Deployment";
              };
            }
            // lib.optionalAttrs noSurge {
              strategy = {
                type = "RollingUpdate";
                rollingUpdate = {
                  maxSurge = 0;
                  maxUnavailable = 1;
                };
              };
            };
          }
          # A PodDisruptionBudget the user sets in proxySpec replaces this one,
          # since one cannot hold both minAvailable and maxUnavailable.
          // lib.optionalAttrs (!(proxyMerged.provider.kubernetes ? envoyPDB)) {
            envoyPDB.minAvailable = 1;
          };
        };
        proxySpec = lib.recursiveUpdate proxyMerged proxySpread;

        # At `node` and `zone`, a patch on the proxy Deployment reaches past
        # the typed fields the spread, the budget, and the placement check
        # read. A path counts as touched when the patch sets it, replaces or
        # deletes an object on the way to it, or holds a strategic-merge
        # directive (`$patch`, `$retainKeys`) on the way to it.
        deploymentPatch = (proxyMerged.provider.kubernetes.envoyDeployment.patch or { }).value or { };
        patchTouches =
          path:
          let
            prefixes = map (n: lib.take n path) (lib.range 0 (builtins.length path - 1));
            atPrefix =
              prefix: if prefix == [ ] then deploymentPatch else lib.attrByPath prefix null deploymentPatch;
            blocked =
              prefix:
              let
                v = atPrefix prefix;
              in
              (prefix != [ ] && lib.hasAttrByPath prefix deploymentPatch && !builtins.isAttrs v)
              || (builtins.isAttrs v && builtins.any (lib.hasPrefix "$") (builtins.attrNames v));
          in
          lib.hasAttrByPath path deploymentPatch || builtins.any blocked prefixes;
        # The typed field to use instead of each Deployment path, or null.
        patchedPaths = {
          "spec.replicas" = "provider.kubernetes.envoyDeployment.replicas";
          "spec.strategy" = "provider.kubernetes.envoyDeployment.strategy";
          "spec.template.spec.topologySpreadConstraints" = null;
          "spec.template.spec.affinity" = "provider.kubernetes.envoyDeployment.pod.affinity";
          "spec.template.spec.nodeName" = null;
          "spec.template.spec.schedulerName" = null;
        };
        patchedProblems = builtins.filter (p: patchTouches (lib.splitString "." p)) (
          builtins.attrNames patchedPaths
        );
        patchProblem =
          lib.optional (kix.availability.atLeast "node" availability && patchedProblems != [ ])
            {
              option = "proxySpec.provider.kubernetes.envoyDeployment.patch";
              message =
                "proxySpec.provider.kubernetes.envoyDeployment.patch modifies ${
                  lib.concatMapStringsSep ", " (p: "`${p}`") patchedProblems
                } on the Envoy proxy Deployment for Gateway `${name}`. "
                + "At availability \"${availability}\", patching replica count, rollout strategy, or pod placement bypasses Kix's derived spread constraints, PodDisruptionBudget, and replica-separation checks.";
              fix =
                "Remove those paths from `proxySpec.provider.kubernetes.envoyDeployment.patch`."
                + lib.optionalString (lib.any (p: patchedPaths.${p} != null) patchedProblems) (
                  " "
                  + lib.concatStringsSep " " (
                    lib.mapAttrsToList (p: use: "Set `proxySpec.${use}` instead of `${p}`.") (
                      lib.filterAttrs (p: use: use != null && builtins.elem p patchedProblems) patchedPaths
                    )
                  )
                );
            };

        # The proxies' final placement and rollout, checked as Kix checks
        # the Deployments it renders.
        proxyDeployment = proxySpec.provider.kubernetes.envoyDeployment or { };
        placementProblems =
          patchProblem
          ++ kix.availability.operandProblems {
            level = availability;
            what = "The Envoy proxy Deployment of Gateway `${name}`";
            option = "proxySpec";
            replicas = proxyReplicas;
            podSpec = proxyDeployment.pod or { };
            podLabels = proxySelector;
            namespace = ns;
            topology = clusterConfig.cluster.topology;
            zones = clusterConfig.cluster.capabilities.availabilityZones or null;
            strategy = proxyDeployment.strategy or { };
          };

        gatewayCrds = kix.contracts.experimental.gatewayApi.helpers.crdsFor {
          inherit scope;
          inherit gatewayApi;
          kinds = [
            "Gateway"
            "HTTPRoute"
          ];
          # The Gateway API release Envoy Gateway 1.10 is built against
          # (go.mod and site/content/en/news/releases/matrix.md upstream).
          minVersion = "1.6";
        };

        # The pods the proxies can reach, or null when no policy limits them.
        reachablePods =
          if
            config.backendPods != null
            && scope.networkPolicyEnforcer != null
            && scope.networkPolicyEnforced.egress
          then
            config.backendPods
          else
            null;
      in
      {
        # The controller creates this Gateway's proxy Deployment, Service,
        # ServiceAccount, and ConfigMap in this namespace, and this Role is
        # what lets it. Its own ClusterRole only reads them.
        infraRole = scope.rbac.mkRoleSet scope {
          subjects = [
            {
              kind = "ServiceAccount";
              inherit (controller.serviceAccount) name namespace;
            }
          ];
          labels = scope.selectorLabels;
          roles."${name}-envoy-gateway-infra" = controller.infraManagerRules;
        };

        proxyPodMonitor =
          if config.metrics.enabled && prometheus != null then
            prometheus.out.mkPodMonitor scope {
              name = "${name}-proxy";
              labels = scope.selectorLabels;
              spec = {
                selector.matchLabels = proxySelector;
                podMetricsEndpoints = [
                  (
                    {
                      portNumber = proxyStatsPort;
                      path = "/stats/prometheus";
                    }
                    // lib.optionalAttrs (config.metrics.interval != null) { inherit (config.metrics) interval; }
                  )
                ];
              };
            }
          else
            null;

        proxyIngress =
          if frontDoorPorts == [ ] || config.clientSources == [ ] then
            null
          else
            kix.operandPolicy {
              inherit scope;
              name = "${name}-proxy-ingress";
              operandOf = "gateway.networking.k8s.io/Gateway/${name}";
              selector = proxySelector;
              # `"all-pods"` in clientSources admits the nodes too (NodePort
              # and load balancer traffic SNATed from a node), so it maps
              # to the `cluster` entity.
              intents.ingress = map (
                source:
                {
                  ports = frontDoorPorts;
                }
                // (
                  if source == "all-pods" then
                    {
                      from = "world";
                      entities = [ "cluster" ];
                    }
                  else
                    { from = source; }
                )
              ) config.clientSources;
            };

        # HTTPRoutes name their backends at runtime, on any port, so the
        # graph cannot see the proxies' upstream connections. The `pods`
        # target reaches every pod, including the controller's xDS and Wasm
        # ports, and leaves out the nodes and the API server. A list of
        # namespaces needs a rule for the controller, which can run in
        # another namespace.
        proxyEgress = kix.operandPolicy {
          inherit scope;
          name = "${name}-proxy-egress";
          operandOf = "gateway.networking.k8s.io/Gateway/${name}";
          selector = proxySelector;
          intents.egress = lib.optional (config.backendPods == null) { to = "pods"; };
          egress = [
            netpol.dnsEgressRule
          ]
          ++ lib.optionals (config.backendPods != null) (
            [
              (netpol.mkServiceEgressRule {
                selector = controller.controlPlane.podSelector;
                inherit (controller) namespace;
                sourceNamespace = ns;
                inherit (controller.controlPlane) ports;
              })
            ]
            ++ map (
              {
                namespace,
                podSelector,
                ports,
              }:
              netpol.mkServiceEgressRule {
                selector = podSelector;
                inherit namespace;
                sourceNamespace = ns;
                ports = map (port: {
                  inherit port;
                  protocol = "TCP";
                }) ports;
              }
            ) (lib.unique config.backendPods)
          );
        };

        # One Certificate per HTTPS listener that names no Secret of its own.
        certificates = builtins.seq certificatesChecked lib.listToAttrs (
          map (
            l:
            lib.nameValuePair l.name (
              (issuerFor l).issuer.out.mkCertificate scope {
                name = certificateName l;
                dnsNames = [ l.hostname ];
              }
            )
          ) certificateListeners
        );

        clientTrafficPolicy =
          if config.clientTrafficPolicy == null then
            null
          else
            scope.mkCR controller.crds.ClientTrafficPolicy {
              inherit name;
              labels = scope.selectorLabels;
              spec = gatewayClientTraffic;
            };

        httpsClientTrafficPolicy =
          if config.httpsClientTrafficPolicy == { } then
            null
          else if !hasHttps then
            scope.fail {
              option = "httpsClientTrafficPolicy";
              message = "`httpsClientTrafficPolicy` is set, but this Gateway has no HTTPS listener to apply it to. Kix omits HTTPS listeners that have neither `tls.certificateRefs` nor a `clusterIssuer` dependency.";
              fix = "Configure an HTTPS listener with a certificate (`tls.certificateRefs` or `deps.clusterIssuer`), or remove `httpsClientTrafficPolicy`.";
            }
          else if sharedHttpsListeners == [ ] then
            null
          else
            scope.mkCR controller.crds.ClientTrafficPolicy {
              name = "${name}-https";
              labels = scope.selectorLabels;
              spec = listenerClientTrafficSpec sharedHttpsListeners [ httpsClientTraffic ];
            };

        # One policy per listener in `listenerClientTrafficPolicies`.
        listenerClientTrafficPolicies =
          if listenerClientTrafficProblems != [ ] then
            scope.fail listenerClientTrafficProblems
          else
            lib.listToAttrs (
              map (
                l:
                lib.nameValuePair l.name (
                  scope.mkCR controller.crds.ClientTrafficPolicy {
                    name = "${name}-listener-${l.name}";
                    labels = scope.selectorLabels;
                    spec = listenerClientTrafficSpec [ l ] (
                      lib.optional (l.protocol == "HTTPS") httpsClientTraffic
                      ++ [
                        (policySpec "listenerClientTrafficPolicies.${l.name}"
                          config.listenerClientTrafficPolicies.${l.name}
                        )
                      ]
                    );
                  }
                )
              ) (builtins.filter hasOwnClientTraffic activeListeners)
            );

        backendTrafficPolicy =
          if config.backendTrafficPolicy == null then
            null
          else
            scope.mkCR controller.crds.BackendTrafficPolicy {
              inherit name;
              labels = scope.selectorLabels;
              spec = backendTraffic;
            };

        securityPolicy =
          if config.securityPolicy == { } then
            null
          else
            scope.mkCR controller.crds.SecurityPolicy {
              inherit name;
              labels = scope.selectorLabels;
              spec = policySpec "securityPolicy" config.securityPolicy;
            };

        # Attached to the redirected HTTP listeners by name, which admit
        # routes of this namespace only, so no application route competes
        # with it.
        httpsRedirect =
          if unknownExcepted != [ ] then
            scope.fail {
              option = "httpsRedirectExcept";
              message = "`httpsRedirectExcept` lists ${
                lib.concatMapStringsSep ", " (n: "\"${n}\"") unknownExcepted
              }, but this Gateway has no HTTP listener with that name. Its HTTP listeners: ${
                if httpListeners == [ ] then "none" else lib.concatMapStringsSep ", " (l: l.name) httpListeners
              }.";
              fix = "Set `httpsRedirectExcept` to names of listeners in `listeners` with `protocol = \"HTTP\"`. Kix never redirects other listeners.";
            }
          else if config.httpsRedirectExcept != [ ] && !config.httpsRedirect then
            scope.fail {
              option = "httpsRedirectExcept";
              message = "`httpsRedirectExcept` is set, but `httpsRedirect` is `false`, so this Gateway redirects no HTTP listener.";
              fix = "Set `httpsRedirect = true`, or remove `httpsRedirectExcept`.";
            }
          else if !config.httpsRedirect then
            null
          else if httpListeners == [ ] || !hasHttps then
            scope.fail {
              option = "httpsRedirect";
              message = "`httpsRedirect` is `true`, but this Gateway has ${
                if hasHttps then "no HTTP listener to redirect from" else "no HTTPS listener to redirect to"
              }. Kix omits HTTPS listeners that have neither `tls.certificateRefs` nor a `clusterIssuer` dependency.";
              fix = "Configure an HTTP listener and an HTTPS listener with a certificate (`tls.certificateRefs` or `deps.clusterIssuer`), or set `httpsRedirect = false`.";
            }
          else if redirectedListeners == [ ] then
            scope.fail {
              option = "httpsRedirectExcept";
              message = "`httpsRedirectExcept` lists every HTTP listener of this Gateway (${
                lib.concatMapStringsSep ", " (l: l.name) httpListeners
              }), so `httpsRedirect` has no HTTP listener to redirect from.";
              fix = "Remove a listener from `httpsRedirectExcept`, or remove both `httpsRedirect` and `httpsRedirectExcept` to serve plain HTTP on every HTTP listener.";
            }
          else
            scope.mkCR gatewayCrds.HTTPRoute {
              name = "${name}-https-redirect";
              labels = scope.selectorLabels;
              spec = {
                parentRefs = map (l: {
                  name = self.gateway.out.name;
                  sectionName = l.name;
                }) redirectedListeners;
                rules = [
                  {
                    filters = [
                      {
                        type = "RequestRedirect";
                        requestRedirect = {
                          scheme = "https";
                          statusCode = config.httpsRedirectStatusCode;
                        };
                      }
                    ];
                  }
                ];
              };
            };

        envoyProxy =
          scope.mkCR controller.crds.EnvoyProxy {
            inherit name;
            labels = scope.selectorLabels;
            spec = if placementProblems != [ ] then scope.fail placementProblems else proxySpec;
          }
          // {
            _warnings = lib.optional (loadBalancerBinding == null && proxyServiceType == "LoadBalancer") {
              rule = "loadBalancerUnverified";
              clusterOption = "cluster.roles.loadBalancer.binding";
              message = "cluster.roles.loadBalancer.binding is not set, so Kix configured EnvoyProxy '${ns}/${name}' with a LoadBalancer Service for Gateway '${ns}/${name}'. If the cluster has no load balancer controller, that Service will never get an address, Gateway '${ns}/${name}' will never become Programmed, and `kix deploy` will time out.";
              fix = "Set `cluster.roles.loadBalancer.binding = \"shadowable\";` if the cluster provides a load balancer, or `\"absent\";` so Kix configures a NodePort Service instead.";
            };
          };

        gateway =
          if activeListeners == [ ] then
            scope.fail {
              option = "listeners";
              message = "Gateway '${ns}/${name}' has no active listeners; Kubernetes requires at least one listener on a Gateway. Kix omits HTTPS listeners that have an empty `tls.certificateRefs` list.";
              fix = "Add an active listener in `config.listeners`, or set `tls.certificateRefs` on an HTTPS listener.";
            }
          else
            scope.mkCR gatewayCrds.Gateway {
              inherit name;
              labels = scope.selectorLabels;
              # The controller needs the Role to create the proxies, and the
              # proxies need their network policy to become ready.
              # The policies come first, so the Gateway never serves without
              # an allow-list, a TLS floor, or a time limit it was given.
              # Each listener names its Certificate's Secret, which already
              # makes the Gateway wait for the Certificate.
              requires =
                builtins.attrValues self.infraRole
                ++ builtins.attrValues self.listenerClientTrafficPolicies
                ++ [
                  self.proxyIngress
                  self.proxyEgress
                  self.clientTrafficPolicy
                  self.httpsClientTrafficPolicy
                  self.backendTrafficPolicy
                  self.securityPolicy
                ];
              spec = {
                # The class name carries the envoy-gateway-controller instance's
                # context, so the Gateway waits for the controller.
                gatewayClassName = controller.gatewayClassName;
                infrastructure.parametersRef = {
                  group = "gateway.envoyproxy.io";
                  kind = "EnvoyProxy";
                  name = self.envoyProxy.out.name;
                };
                listeners = activeListeners;
              }
              // lib.optionalAttrs (config.addresses != [ ]) {
                addresses = map (lib.filterAttrs (_: v: v != null)) config.addresses;
              };
            };

        root = {
          resource = self.gateway;
          requires = [ self.httpsRedirect ];
          out = kix.contracts.gateway.check scope {
            gatewayRef = {
              name = self.gateway.out.name;
              namespace = ns;
            };
            listeners = activeListeners;
            # Raw labels: the reader writes a policy selector from them and
            # already depends on this instance through gatewayRef.
            podSelector = proxySelector;
            podNamespace = ns;
            # A ClusterIP Service is reachable from inside the cluster
            # only. Any other type may be reachable from the internet,
            # whatever allow-list the Gateway carries.
            public = proxyServiceType != "ClusterIP";
            backendPods = reachablePods;
            inherit (controller) version crds;
          };
        };
      }
    )

    ./alerts.nix
  ];
}
