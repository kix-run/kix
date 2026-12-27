# Build Ingress, Gateway API HTTPRoute, and `kix.expose` route parts.
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail ownWarnings;
  kixAnnotations = import ../core/annotations.nix;
  kixKeys = kixAnnotations.keys;
  gatewayContract = (import ../../contracts { inherit lib; }).gateway;

  # Return `port`, or the port `svc` publishes. `fail` raises the error when
  # neither is set, so a caller that holds a scope passes `scope.fail`.
  resolveServicePort =
    fail: caller: port: svc:
    if port != null then
      port
    else if svc ? out.port then
      builtins.fromJSON (builtins.unsafeDiscardStringContext svc.out.port)
    else
      fail {
        message = "${caller}: service '${svc.name or "unknown"}' has no out.port.";
        fix = "Specify port explicitly.";
      };

  # Return `out.externalRouter` of an `ingressNginx` dependency, or null. An
  # ingress controller sets it when the proxy for its Ingresses is a load
  # balancer outside the cluster, such as an AWS Application Load Balancer.
  # Requests then come from addresses outside the cluster, and the load
  # balancer, not a certificate Secret, decides whether the host serves HTTPS.
  # The controller must write the address of the load balancer to the status of
  # each Ingress, because a deploy waits for it. Its fields:
  #   scheme       "http" or "https".
  #   annotations  optional: what every Ingress needs for this load balancer.
  #   httpsFix     optional: how to give the load balancer a certificate.
  externalRouterOf =
    ingressNginx: if ingressNginx == null then null else ingressNginx.out.externalRouter or null;

  # The readiness rule of an Ingress behind an `externalRouter`: its load
  # balancer has an address. Without the rule a deploy counts an Ingress as
  # ready as soon as it exists, because an in-cluster proxy may never write one.
  addressReadiness.${kixKeys.readiness} = builtins.toJSON {
    path = "/status/loadBalancer/ingress";
    present = true;
  };

  # Select the Gateway listener that an HTTPRoute for `host` in `scope` attaches
  # to, returning `{ scheme; port; }` or null when the gateway does not publish
  # `out.listeners`.
  #
  # Matches HTTP and HTTPS listeners whose `hostname` is unset, exact, or a
  # matching `*.` wildcard, and whose `allowedRoutes.namespaces.from` admits
  # the route namespace (`Same` when unset). A `Selector` on the label
  # `kubernetes.io/metadata.name`, which every namespace carries with its own
  # name, is checked against the route namespace. Any other selector cannot
  # be verified statically, so its listener is ranked below verified
  # listeners with a warning. Throws when no listener accepts the route.
  gatewayListener =
    {
      name,
      host,
      optionPath,
      scope,
      gateway,
    }:
    let
      gwRef = gateway.out.gatewayRef;
      gwLabel = "Gateway ${gwRef.namespace}/${gwRef.name}";
      routeNs = scope.namespaceName;
      listeners = gateway.out.listeners or null;

      hostnameOf = l: l.hostname or null;
      fromOf = l: l.allowedRoutes.namespaces.from or null;

      # The namespaces a selector admits by name, or null when it selects
      # by anything else.
      nameLabel = "kubernetes.io/metadata.name";
      namesAdmitted =
        l:
        let
          selector = l.allowedRoutes.namespaces.selector or { };
          labels = selector.matchLabels or { };
          expressions = selector.matchExpressions or [ ];
          byLabel = labels == { ${nameLabel} = labels.${nameLabel} or null; } && expressions == [ ];
          byExpression =
            labels == { }
            && builtins.length expressions == 1
            && (builtins.head expressions).key or null == nameLabel
            && (builtins.head expressions).operator or null == "In";
        in
        if byLabel then
          [ labels.${nameLabel} ]
        else if byExpression then
          (builtins.head expressions).values or [ ]
        else
          null;

      hostMatches =
        l:
        let
          h = hostnameOf l;
        in
        h == null || h == host || (lib.hasPrefix "*." h && lib.hasSuffix (lib.removePrefix "*" h) host);

      # Return "verified", "unverified" (for `Selector`), or a rejection reason.
      verdict =
        l:
        let
          from = fromOf l;
        in
        if
          !(builtins.elem l.protocol [
            "HTTP"
            "HTTPS"
          ])
        then
          "protocol is ${l.protocol}"
        else if !(hostMatches l) then
          "hostname \"${hostnameOf l}\" does not match"
        else if from == "All" then
          "verified"
        else if from == "Selector" then
          if namesAdmitted l == null then
            "unverified"
          else if builtins.elem routeNs (namesAdmitted l) then
            "verified"
          else
            "allowedRoutes.namespaces.selector allows only ${
              lib.concatMapStringsSep ", " (n: "\"${n}\"") (namesAdmitted l)
            }"
        else if gwRef.namespace == routeNs then
          "verified"
        else
          "allowedRoutes.namespaces.from is ${
            if from == null then "unset (Same)" else from
          } and the Gateway is in \"${gwRef.namespace}\"";

      judged = lib.imap0 (i: l: {
        inherit i l;
        v = verdict l;
        scheme = if l.protocol == "HTTPS" then "https" else "http";
      }) listeners;

      candidates = builtins.filter (j: j.v == "verified" || j.v == "unverified") judged;

      rank = j: [
        (if j.v == "verified" then 0 else 1)
        (if j.scheme == "https" then 0 else 1)
        (if j.l.port == (if j.scheme == "https" then 443 else 80) then 0 else 1)
        j.i
      ];
      chosen = builtins.head (builtins.sort (a: b: rank a < rank b) candidates);

      checked = builtins.concatStringsSep ", " (map (j: "${j.l.name} (${j.v})") judged);
    in
    if listeners == null then
      null
    else if candidates == [ ] then
      scope.fail (
        {
          message = "${gwLabel} has no HTTP or HTTPS listener that accepts host \"${host}\" from namespace \"${routeNs}\", so the HTTPRoute would not attach. Checked: ${
            if judged == [ ] then "no listeners" else checked
          }.";
          fix = "Allow namespace \"${routeNs}\" on a matching listener of the Gateway instance, or set ${optionPath}.host (or ${optionPath}.extraHosts) to a hostname an existing listener accepts.";
        }
        # A selector on the namespace's name passed with a warning in
        # earlier releases, so its refusal carries the change record's id.
        //
          lib.optionalAttrs (builtins.any (j: lib.hasPrefix "allowedRoutes.namespaces.selector" j.v) judged)
            {
              id = "K6232";
            }
      )
    else
      {
        inherit (chosen) scheme;
        inherit (chosen.l) port;
        warnings = lib.optional (chosen.v == "unverified") {
          rule = "library.listenerSelectorUnverified";
          message =
            "HTTPRoute '${name}' uses ${gwLabel} listener '${chosen.l.name}', which restricts "
            + "namespaces with a label selector (`allowedRoutes.namespaces.from = \"Selector\"`). "
            + "Kix only checks selectors on the `kubernetes.io/metadata.name` label, so it assumes namespace '${routeNs}' matches "
            + "when computing the route's URL. Make sure namespace '${routeNs}' matches the "
            + "listener's selector, or set `allowedRoutes.namespaces.from = \"All\"` on the listener.";
        };
      };

  # Ends the fix of an error that asks for one route dependency less.
  aliasNote = "An instance whose name or alias is `gateway` or `ingressNginx` is wired even without a `deps` entry. To stop that, set `aliases = [ ]` on it, rename it if it has such a name, and list it in `deps` where you still use it.";

  # The external-dns annotation that names the controller an object belongs
  # to, under the prefix external-dns reads and under the older one it can be
  # told to read as well.
  dnsControllerKeys = [
    "external-dns.kubernetes.io/controller"
    "external-dns.alpha.kubernetes.io/controller"
  ];

  # The ingress-nginx annotations that limit who can reach an application.
  # An HTTPRoute can carry them, but no Gateway acts on them.
  nginxAccessKeys = [
    "nginx.ingress.kubernetes.io/auth-url"
    "nginx.ingress.kubernetes.io/auth-type"
    nginxClientCertificateKey
    "nginx.ingress.kubernetes.io/whitelist-source-range"
    "nginx.ingress.kubernetes.io/allowlist-source-range"
    "nginx.ingress.kubernetes.io/denylist-source-range"
  ];
  nginxClientCertificateKey = "nginx.ingress.kubernetes.io/auth-tls-secret";

  # Compute the public route record that one `kix.expose` call publishes:
  # `{ via; host; rawHost; scheme; url; urlOrNull; writesIngress; writesHTTPRoute; }`.
  # `settings` is the `kix.options.ingress` set that the call reads, found at
  # `optionPath` in the instance's config. `route` is the call's route id, or
  # null.
  #
  # `via` is "gateway", "ingress", or null when no route is configured. An
  # instance with both an Ingress and an HTTPRoute takes it from
  # `settings.primary`, and `writesIngress` and `writesHTTPRoute` say which of
  # the two objects exist.
  # `scheme` is null when the gateway does not publish `out.listeners` (such as
  # a `kix.mkImport`). `url` throws when no route or scheme is available, while
  # `urlOrNull` returns null for packages that can run without a public URL.
  # Reading only `settings`, `clusterConfig`, `scope`, and exposure dependencies
  # avoids forcing `self` so any part can read `exposure`.
  exposureOf =
    {
      name,
      route,
      settings,
      optionPath,
      clusterConfig,
      scope,
      gateway,
      ingressNginx,
      clusterIssuer,
      deriveHost ? true,
      # Whether the route uses something an Ingress cannot do, so that it can
      # never be written both ways.
      gatewayOnly ? false,
    }:
    let
      publicDomain = clusterConfig.cluster.domain or null;
      configHost = settings.host or null;
      # A route id lengthens the name, so check that it still fits in the
      # first label of the host. A DNS label holds at most 63 characters.
      derivedHost =
        if route != null && builtins.stringLength name > 63 then
          scope.fail {
            message = "kix.expose: route \"${route}\" has no `${optionPath}.host`, so Kix derives its host from the name \"${name}\", which is ${toString (builtins.stringLength name)} characters long. A DNS label can be at most 63 characters.";
            fix = "Set `${optionPath}.host` on the instance to a full hostname, or shorten the instance name or the route id.";
            option = "${optionPath}.host";
          }
        else
          "${name}.${publicDomain}";
      candidateHost =
        if configHost != null then
          configHost
        else if deriveHost && publicDomain != null then
          derivedHost
        else
          null;

      # Ignore unrelated instances named `gateway` (such as an OpenTelemetry
      # Collector) that do not claim the gateway contract.
      hasGateway = gateway != null && gatewayContract.helpers.claims gateway;
      # Validate the gateway contract when `listener` is forced by the
      # HTTPRoute.
      checkedGateway = if hasGateway then gatewayContract.require scope gateway else null;
      hasIngress = ingressNginx != null;

      primary = settings.primary or null;
      # Fail when `primary` is set and there is nothing to choose between.
      primaryCheck =
        if primary != null && !(hasGateway && hasIngress) then
          scope.fail {
            option = "${optionPath}.primary";
            message = "`${optionPath}.primary` is \"${primary}\", but this route has ${
              if hasGateway then
                "a `gateway` dependency and no `ingressNginx` dependency"
              else if hasIngress then
                "an `ingressNginx` dependency and no `gateway` dependency"
              else
                "neither a `gateway` nor an `ingressNginx` dependency"
            }. The setting is only for a route that has both an Ingress and an HTTPRoute, and that needs both dependencies.";
            fix = "Remove `${optionPath}.primary`.";
          }
        else
          null;

      via =
        if candidateHost == null then
          null
        else if hasGateway && hasIngress then
          if primary != null then
            primary
          else
            scope.fail {
              message = "Both `gateway` and `ingressNginx` dependencies are wired to this instance, so Kix cannot choose whether to create an HTTPRoute or an Ingress.";
              fix =
                (
                  if gatewayOnly then
                    "Wire `deps.gateway` without `deps.ingressNginx`, because this route uses something that an Ingress cannot do."
                  else
                    "Wire exactly one via deps in the cluster definition."
                )
                +
                  lib.optionalString (settings ? primary && !gatewayOnly)
                    " To create both while you move the instance from one to the other, set `${optionPath}.primary` to \"ingress\" or \"gateway\", whichever its URL and DNS record should use now."
                + " ${aliasNote}";
            }
        else if hasGateway then
          "gateway"
        else if hasIngress then
          "ingress"
        else
          null;
      writesHTTPRoute = via != null && hasGateway;
      writesIngress = via != null && hasIngress;
      rawHost = if via != null then candidateHost else null;
      host = if rawHost == null then null else builtins.unsafeDiscardStringContext rawHost;

      listener =
        if writesHTTPRoute then
          gatewayListener {
            inherit
              name
              host
              optionPath
              scope
              ;
            gateway = checkedGateway;
          }
        else
          null;

      scheme =
        if via == "ingress" then
          if externalRouterOf ingressNginx != null then
            (externalRouterOf ingressNginx).scheme
          else if clusterIssuer != null then
            "https"
          else
            "http"
        else if via == "gateway" && listener != null then
          listener.scheme
        else
          null;

      defaultPort = if scheme == "https" then 443 else 80;
      portSuffix = lib.optionalString (
        via == "gateway" && listener != null && listener.port != defaultPort
      ) ":${toString listener.port}";

      urlOrNull = if scheme == null then null else "${scheme}://${host}${portSuffix}";
      gwRef = checkedGateway.out.gatewayRef;
      missing =
        if !hasGateway && !hasIngress then
          "nothing routes to it: wire a gateway or ingressNginx dependency"
        else if candidateHost == null then
          if deriveHost then
            "its route has no host: set ${optionPath}.host on the instance or cluster.domain"
          else
            "its route has no host: set ${optionPath}.host on the instance"
        else
          "Gateway ${gwRef.namespace}/${gwRef.name} publishes no out.listeners, so Kix cannot tell which listener the HTTPRoute attaches to, or its scheme and port: use a gateway instance that publishes out.listeners";
    in
    {
      inherit
        via
        host
        rawHost
        scheme
        urlOrNull
        writesIngress
        writesHTTPRoute
        primaryCheck
        # The listener the HTTPRoute attaches to. Reading it fails when no
        # listener accepts the route.
        listener
        ;
      # Warnings about the HTTPRoute, which `kix.expose` attaches to it.
      warnings = if listener != null then listener.warnings else [ ];
      url =
        if urlOrNull != null then
          urlOrNull
        else
          scope.fail {
            message = "This package needs a public URL (`exposure.url`) for this instance, and ${missing}.";
            fix = "If the package has an option for its URL, set that instead.";
          };
    };
  # Return the Gateway API path match type for `t`, a `pathType` in the
  # names an Ingress uses (`Prefix` or `Exact`). The Gateway API names
  # `PathPrefix` and `RegularExpression` pass too, so an HTTPRoute can use
  # them. Every helper that writes an HTTPRoute rule maps its `pathType`
  # through here.
  gatewayPathType =
    fail: caller: t:
    if t == "Prefix" || t == "PathPrefix" then
      "PathPrefix"
    else if t == "Exact" || t == "RegularExpression" then
      t
    else
      fail {
        message = "${caller}: Gateway API HTTPRoute rules do not support `pathType = \"${toString t}\"`.";
        fix = "Set `pathType` to `\"Prefix\"` (the default, mapped to `\"PathPrefix\"`), `\"PathPrefix\"`, `\"Exact\"`, or `\"RegularExpression\"`.";
      };

  # The methods a Gateway API HTTPRouteMatch accepts.
  httpMethods = [
    "GET"
    "HEAD"
    "POST"
    "PUT"
    "DELETE"
    "CONNECT"
    "OPTIONS"
    "TRACE"
    "PATCH"
  ];

  # Return an HTTPRoute for `host` and `extraHosts` attached to `parentRef`.
  # Its rules are `extraRules`, then one rule per entry of `rules`, each
  # `{ path; pathType; service; port; methods ? null; }` with a Gateway API
  # `pathType`, the backend Service's name and port, and the HTTP methods
  # the rule matches (null for every method). `timeouts` (null omits them) and
  # `filters` go on every rule built from `rules`.
  mkHTTPRoute =
    {
      name,
      host,
      parentRef,
      timeouts,
      extraHosts,
      filters,
      extraRules,
      rules,
    }:
    {
      apiVersion = "gateway.networking.k8s.io/v1";
      kind = "HTTPRoute";
      inherit name;
      spec = {
        parentRefs = [
          (
            {
              name = parentRef.name;
            }
            // lib.optionalAttrs (parentRef ? namespace) { namespace = parentRef.namespace; }
          )
        ];
        hostnames = [ host ] ++ extraHosts;
        rules =
          extraRules
          ++ map (
            r:
            {
              # One match per method, or one for every method.
              matches =
                let
                  path = {
                    type = r.pathType;
                    value = r.path;
                  };
                in
                if (r.methods or null) == null then
                  [ { inherit path; } ]
                else
                  map (method: { inherit path method; }) r.methods;
              backendRefs = [
                {
                  name = r.service;
                  inherit (r) port;
                }
              ];
            }
            // lib.optionalAttrs (timeouts != null) { inherit timeouts; }
            // lib.optionalAttrs (filters != [ ]) { inherit filters; }
          ) rules;
      };
    };
in
rec {
  inherit resolveServicePort;

  ingress = {
    fromService =
      {
        name,
        host,
        path ? "/",
        pathType ? "Prefix",
        port ? null,
        className ? null,
        tls ? [ ],
        ...
      }@cfg:
      svc:
      let
        servicePort = resolveServicePort fail "ingress.fromService" port svc;
        passthrough = removeAttrs cfg [
          "name"
          "host"
          "path"
          "pathType"
          "port"
          "className"
          "tls"
        ];
      in
      {
        apiVersion = "networking.k8s.io/v1";
        kind = "Ingress";
        inherit name;
        spec = {
          rules = [
            {
              inherit host;
              http.paths = [
                {
                  inherit path pathType;
                  backend.service = {
                    name = svc.out.name;
                    port.number = servicePort;
                  };
                }
              ];
            }
          ];
        }
        // lib.optionalAttrs (className != null) { ingressClassName = className; }
        // lib.optionalAttrs (tls != [ ]) { inherit tls; };
      }
      // passthrough;
  };

  httpRoute = {
    fromService =
      {
        name,
        host,
        parentRef,
        path ? "/",
        pathType ? "Prefix",
        port ? null,
        # Per-rule Gateway API HTTPRoute timeouts, such as
        # `{ request = "0s"; backendRequest = "0s"; }` to disable timeouts for
        # streaming backends. Null omits the field.
        timeouts ? null,
        # Further hostnames after `host`, filters added to the rule, and
        # whole rules placed before it.
        extraHosts ? [ ],
        filters ? [ ],
        extraRules ? [ ],
        ...
      }@cfg:
      svc:
      mkHTTPRoute {
        inherit
          name
          host
          parentRef
          timeouts
          extraHosts
          filters
          extraRules
          ;
        rules = [
          {
            inherit path;
            pathType = gatewayPathType fail "httpRoute.fromService (${name})" pathType;
            service = svc.out.name;
            port = resolveServicePort fail "httpRoute.fromService" port svc;
          }
        ];
      }
      // removeAttrs cfg [
        "name"
        "host"
        "parentRef"
        "path"
        "pathType"
        "port"
        "timeouts"
        "extraHosts"
        "filters"
        "extraRules"
      ];

    # Build an HTTPRoute with one rule per entry in `paths`. An entry's
    # `pathType` uses the Ingress names, as `kix.expose` `paths` do.
    fromPaths =
      {
        name,
        host,
        parentRef,
        timeouts ? null,
        extraHosts ? [ ],
        filters ? [ ],
        extraRules ? [ ],
        annotations ? { },
        # List of `{ path; pathType ? "Prefix"; svc; port ? null; }`.
        paths,
      }:
      let
        caller = "httpRoute.fromPaths (${name})";
      in
      mkHTTPRoute {
        inherit
          name
          host
          parentRef
          timeouts
          extraHosts
          filters
          extraRules
          ;
        rules = map (p: {
          inherit (p) path;
          pathType = gatewayPathType fail caller (p.pathType or "Prefix");
          service = p.svc.out.name;
          port = resolveServicePort fail caller (p.port or null) p.svc;
        }) paths;
      }
      // {
        inherit annotations;
      };
  };

  # Expose a Service (or a list of path backends) via a Gateway API HTTPRoute
  # or an Ingress resource, and publish route metadata in the part
  # `exposure`, or `<route>Exposure` when `route` is set.
  #
  # With `primary` in the route's option set, it builds both for the same
  # hosts. The primary object is the part `route`, and the other one is the
  # part `routeSecondary`. external-dns skips the secondary object, so a name
  # never has both addresses.
  #
  # A second call on the same instance sets `route`, which gives its
  # resources, settings, and parts names of their own.
  expose =
    {
      service ? null,
      paths ? null,
      # Route id, such as "admin": a lowercase letter, then lowercase letters
      # and digits, so every name derived from it is a Nix identifier. Null
      # names the route after the instance, reads `config.ingress`, and
      # uses the parts `route` and `exposure`. "admin" names the route
      # `<instance>-admin`, reads `config.admin.ingress`, which the package
      # must declare, and uses the parts `adminRoute` and `adminExposure`.
      # The TLS Secret, the ACME solver policy, the controller network
      # policies, and the derived host `<name>.<cluster.domain>` follow the
      # route's name.
      route ? null,
      # Removed arguments. Passing either fails the build with the id of
      # the change record that removed them.
      partName ? null,
      exposurePart ? null,
      defaultAnnotations ? { },
      port ? null,
      # Per-rule HTTPRoute timeouts in Gateway mode. Ignored in Ingress mode.
      # The `timeouts` of the route's option set replace them.
      timeouts ? null,
      # Gateway API HTTPRouteFilter entries added to every rule the route
      # builds, and whole HTTPRouteRule entries placed before them, such as
      # a redirect on one exact path. Both need a Gateway: when the call
      # writes an Ingress the build fails, because an Ingress has neither.
      # The `filters` of the route's option set follow these filters, and
      # replace those of the same type.
      filters ? [ ],
      extraRules ? [ ],
      # When false, require an explicit `host` in the route's option set
      # instead of falling back to `<name>.<cluster.domain>`.
      deriveHost ? true,
    }@exposeArgs:
    {
      self,
      config,
      clusterConfig,
      scope,
      lib,
      gateway ? null,
      ingressNginx ? null,
      clusterIssuer ? null,
      ...
    }:
    let
      removedArgs = builtins.filter (a: exposeArgs ? ${a}) [
        "partName"
        "exposurePart"
      ];

      validRoute =
        route == null || (builtins.isString route && builtins.match "[a-z][a-z0-9]*" route != null);

      routeRefusal = scope.fail {
        message =
          if builtins.isString route then
            "kix.expose: route \"${route}\" is not a valid route id. A route id must start with a lowercase letter and contain only lowercase letters and digits."
          else
            "kix.expose: `route` must be a string, but this call passes a value of type ${builtins.typeOf route}.";
        fix = "Set `route` to an id such as \"admin\" or \"admin2\".";
      };

      name = if route == null then scope.instanceName else "${scope.instanceName}-${route}";
      optionPath = if route == null then "ingress" else "${route}.ingress";
      routePart = if route == null then "route" else "${route}Route";
      exposureAttr = if route == null then "exposure" else "${route}Exposure";

      # A package without ingress options gets the defaults for its first
      # route. A named route needs its own option set.
      missingSettings = route != null && !((config.${route} or { }) ? ingress);
      settings = if route == null then config.ingress or { } else config.${route}.ingress;

      _modeCheck =
        if service == null && paths == null then
          scope.fail {
            message = "kix.expose was called without `service` or `paths`, so Kix has no backend Service to route to.";
            fix = "Pass `service = \"<part>\";` to expose one Service part, or `paths = [ { path = \"/...\"; service = \"<part>\"; } ];` to route URL paths across Services.";
          }
        else if service != null && paths != null then
          scope.fail {
            message = "kix.expose sets both `service` and `paths`, which are mutually exclusive.";
            fix = "Keep `service` to route all traffic to one Service part, or keep `paths` to route by URL path, and remove the other.";
          }
        else
          null;

      svc = if service != null then self.${service} else null;

      info = exposureOf {
        inherit
          name
          route
          settings
          optionPath
          clusterConfig
          scope
          gateway
          ingressNginx
          clusterIssuer
          deriveHost
          ;
        gatewayOnly = methodPaths != [ ] || ruleFilters != [ ] || extraRules != [ ];
      };

      effectiveHost = info.rawHost;
      hasExposure = info.via != null;
      inherit (info) writesHTTPRoute writesIngress;
      writesBoth = writesHTTPRoute && writesIngress;
      externalRouter = if writesIngress then externalRouterOf ingressNginx else null;
      outsideRouter = externalRouter != null;
      hasTls = writesIngress && clusterIssuer != null && !outsideRouter;
      tlsSecretName = "${name}-tls";

      ingressClassName =
        ingressNginx.out.ingressClassName or (scope.fail {
          dependency = "ingressNginx";
          message = "Kix cannot build Ingress ${scope.namespaceName}/${name} because the ingressNginx dependency does not set out.ingressClassName (the class name for spec.ingressClassName).";
          fix = "If ingressNginx uses kix.mkImport, set out.ingressClassName = \"<class>\" on that import. If it is a custom package, set root.out.ingressClassName = \"<class>\", or use a controller package that sets out.ingressClassName (such as packages.experimental.ingress-nginx).";
        });

      configAnnotations = settings.annotations or { };
      routerAnnotations = lib.optionalAttrs outsideRouter (
        addressReadiness // externalRouter.annotations or { }
      );
      # Annotations of the object that routes `way`, "ingress" or "gateway".
      # external-dns skips an object whose `controller` annotation names
      # another controller. Without it, external-dns reads the hosts of both
      # objects and publishes the addresses of both.
      annotationsFor =
        way:
        lib.optionalAttrs (way == "ingress") routerAnnotations
        // defaultAnnotations
        // configAnnotations
        // lib.optionalAttrs (way != info.via) (lib.genAttrs dnsControllerKeys (_: "none"));

      # An access limit that only the Ingress applies leaves the way through
      # the Gateway open. A warning, because the annotations stay on the
      # Ingress during a move, and Kix cannot see the Gateway's own policies.
      accessKeysIn = annotations: builtins.filter (k: annotations ? ${k}) nginxAccessKeys;
      accessKeys = accessKeysIn (defaultAnnotations // configAnnotations);
      accessWarnings = lib.optional (accessKeys != [ ]) {
        rule = "library.accessLimitIngressOnly";
        object = {
          kind = "HTTPRoute";
          inherit name;
        };
        message =
          "HTTPRoute ${scope.namespaceName}/${name}: the Gateway ignores ${
            lib.concatMapStringsSep ", " (k: "`${k}`") accessKeys
          }, which ${
            if builtins.length accessKeys == 1 then "works" else "work"
          } only on an Ingress. Anyone who can reach the Gateway can send requests to this "
          + "application, unless the Gateway or a policy for this HTTPRoute sets the same limits.";
        fix =
          "Set the same limits for this HTTPRoute, before its first deploy if it is new. "
          + lib.optionalString (accessKeys != [ nginxClientCertificateKey ]) (
            "With Envoy Gateway, create a SecurityPolicy in namespace ${scope.namespaceName} that targets "
            + "the HTTPRoute. It replaces the Gateway's own SecurityPolicy for this route, so repeat those "
            + "limits in it. "
          )
          + lib.optionalString (builtins.elem nginxClientCertificateKey accessKeys) (
            "For client certificates with Envoy Gateway, set `tls.clientValidation` in the Gateway's "
            + "ClientTrafficPolicy, and in any ClientTrafficPolicy for a single listener that serves this host. "
            + "Make sure that no HTTP listener serves this host, because the policy checks HTTPS listeners only. "
          )
          + "Then "
          + (
            if writesIngress then
              "add `{ rule = \"library.accessLimitIngressOnly\"; namespace = \"${scope.namespaceName}\"; "
              + "object = \"HTTPRoute/${name}\"; accept = true; reason = \"...\"; }` to `scorecard.exceptions`."
            else
              "remove the ingress-nginx annotations from ${
                lib.concatStringsSep " and " (
                  lib.optional (accessKeysIn configAnnotations != [ ]) "`config.${optionPath}.annotations`"
                  ++ lib.optional (
                    accessKeysIn defaultAnnotations != [ ]
                  ) "`defaultAnnotations` in the package's `kix.expose` call"
                )
              }."
          );
      };

      # The order of a deploy when `primary` changes. The new primary object
      # loses its `controller` annotation before the other object gets one,
      # so at every moment external-dns finds the host on at least one of
      # them. The part is read from `self`, which has the instance's
      # `partsOverlays`.
      orderFor = way: lib.optionalAttrs (way != info.via) { requires = [ self.${routePart} ]; };

      dnsControllerCheck =
        let
          setByPackage = builtins.filter (k: defaultAnnotations ? ${k}) dnsControllerKeys;
          setByInstance = builtins.filter (k: configAnnotations ? ${k}) dnsControllerKeys;
          fromInstance = setByInstance != [ ];
          set = if fromInstance then setByInstance else setByPackage;
          keys = lib.concatMapStringsSep " and " (k: "`${k}`") set;
          several = builtins.length set > 1;
          skipped = if info.via == "ingress" then "HTTPRoute" else "Ingress";
        in
        if writesBoth && setByInstance ++ setByPackage != [ ] then
          scope.fail (
            {
              message = "${
                if fromInstance then "`${optionPath}.annotations`" else "This package"
              } sets the annotation${lib.optionalString several "s"} ${keys}. While `${optionPath}.primary` is set, Kix sets ${
                if several then "them" else "it"
              } to \"none\" on the ${skipped}, so that external-dns skips the ${skipped}.";
              fix =
                if fromInstance then
                  "Remove ${keys} from `${optionPath}.annotations` while `${optionPath}.primary` is set."
                else
                  "Remove ${keys} from `defaultAnnotations` in the package's `kix.expose` call. Without that change, this route cannot have an Ingress and an HTTPRoute at the same time.";
            }
            // lib.optionalAttrs fromInstance { option = "${optionPath}.annotations"; }
          )
        else
          null;

      extraHosts = settings.extraHosts or [ ];
      hosts = [ effectiveHost ] ++ extraHosts;
      instanceTimeouts = settings.timeouts or null;
      effectiveTimeouts =
        if instanceTimeouts == null then timeouts else lib.filterAttrs (_: v: v != null) instanceTimeouts;

      # The filters of every rule that Kix builds: the package's, then the
      # instance's. Gateway API accepts the other types once in a rule, so
      # there the instance's filter replaces the package's.
      instanceFilters = settings.filters or [ ];
      repeatableFilters = [
        "ExtensionRef"
        "RequestMirror"
      ];
      replacedFilters = lib.subtractLists repeatableFilters (map (f: f.type or null) instanceFilters);
      listedTwice = lib.unique (
        builtins.filter (t: lib.count (x: x == t) replacedFilters > 1) replacedFilters
      );
      ruleFilters =
        builtins.filter (f: !(builtins.elem (f.type or null) replacedFilters)) filters ++ instanceFilters;

      # Every further hostname must attach to a listener too.
      extraHostListeners =
        if writesHTTPRoute then
          map (
            host:
            gatewayListener {
              inherit
                name
                host
                optionPath
                scope
                ;
              gateway = gatewayContract.require scope gateway;
            }
          ) extraHosts
        else
          [ ];
      extraHostWarnings = lib.concatMap (l: if l == null then [ ] else l.warnings) extraHostListeners;

      # A `paths` entry's `methods` limits it to those HTTP methods, on a
      # Gateway only. Left out, the entry matches every method.
      methodPaths = builtins.filter (p: (p.methods or null) != null) (
        if paths == null then [ ] else paths
      );
      notListMethods = builtins.filter (p: !(builtins.isList p.methods)) methodPaths;
      emptyMethods = builtins.filter (p: p.methods == [ ]) methodPaths;
      unknownMethods = lib.concatMap (
        p:
        map (m: {
          inherit (p) path;
          method = m;
        }) (builtins.filter (m: !(builtins.elem m httpMethods)) p.methods)
      ) (lib.subtractLists notListMethods methodPaths);
      methodsFix = "Set `methods` to a list of some of ${lib.concatStringsSep ", " httpMethods}, in capitals, or remove `methods` to match every method.";
      gatewayOnlyFix =
        if writesBoth then
          "This route cannot use an Ingress and an HTTPRoute at the same time. Remove `${optionPath}.primary`, and wire `deps.gateway` without `deps.ingressNginx`. ${aliasNote}"
        else
          "Route this instance through a Gateway API package (such as `envoy-gateway` or `traefik`) instead of `ingress-nginx`, or wire `deps.gateway` in place of `deps.ingressNginx`. ${aliasNote}";
      _methodsCheck =
        if notListMethods != [ ] then
          let
            p = builtins.head notListMethods;
          in
          scope.fail {
            message = "kix.expose: the `paths` entry ${builtins.toJSON p.path} sets `methods` to ${builtins.toJSON p.methods}, which is not a list.";
            fix = "Write `methods` as a list, such as [ \"GET\" \"HEAD\" ], or remove it to match every method.";
          }
        else if emptyMethods != [ ] then
          let
            p = builtins.head emptyMethods;
          in
          scope.fail {
            message = "kix.expose: the `paths` entry ${builtins.toJSON p.path} sets `methods` to ${builtins.toJSON p.methods}. An empty list would leave the rule with no match, and Gateway API reads that as a match for every request to the route's hosts.";
            fix = methodsFix;
          }
        else if unknownMethods != [ ] then
          let
            u = builtins.head unknownMethods;
          in
          scope.fail {
            message = "kix.expose: the `paths` entry ${builtins.toJSON u.path} lists the method ${builtins.toJSON u.method}, which Gateway API does not accept.";
            fix = methodsFix;
          }
        else if writesIngress && methodPaths != [ ] then
          let
            p = builtins.head methodPaths;
          in
          scope.fail {
            message = "This package limits the `paths` entry ${builtins.toJSON p.path} of the route that `${optionPath}` configures to the methods ${lib.concatStringsSep ", " p.methods}. A Kubernetes Ingress cannot match a method, so through `ingressNginx` that path would accept every method.";
            fix =
              gatewayOnlyFix
              + lib.optionalString (!deriveHost) " To leave this route out instead, remove `${optionPath}.host`.";
          }
        else
          null;

      _ingressCheck =
        if _methodsCheck != null then
          _methodsCheck
        else if builtins.any (f: (f.type or null) == "RequestRedirect") instanceFilters then
          scope.fail {
            option = "${optionPath}.filters";
            message = "`${optionPath}.filters` has a `RequestRedirect` filter, but each rule that gets the filter routes to a Service. Gateway API refuses a rule that has both.";
            fix = "Remove the `RequestRedirect` filter from `${optionPath}.filters`.";
          }
        else if listedTwice != [ ] then
          scope.fail {
            option = "${optionPath}.filters";
            message = "`${optionPath}.filters` has more than one filter of type ${lib.concatStringsSep ", " listedTwice}. Gateway API accepts one of a type in a rule, except for ${lib.concatStringsSep " and " repeatableFilters}.";
            fix = "Merge the filters of the same type into one entry.";
          }
        else if writesIngress && instanceFilters != [ ] then
          scope.fail {
            option = "${optionPath}.filters";
            message = "`${optionPath}.filters` is set, but Kix writes an Ingress for this route, and a Kubernetes Ingress has no filters.";
            fix = "${gatewayOnlyFix} Otherwise, remove `${optionPath}.filters`.";
          }
        else if writesIngress && (filters != [ ] || extraRules != [ ]) then
          scope.fail {
            message = "This package configures Gateway API HTTPRoute ${
              if filters != [ ] then "filters" else "rules"
            }, which Kubernetes Ingress resources do not support. Because this instance is wired to `ingressNginx`, Kix cannot build its route.";
            fix = gatewayOnlyFix;
          }
        else
          null;

      # Refuse a route whose backends the Gateway's proxies cannot reach. The
      # backends are Services of this instance, in its own namespace.
      _reachCheck =
        let
          reachable = gateway.out.backendNamespaces or null;
          gw = gateway.out.gatewayRef;
          # The pods of this namespace that the proxies reach.
          podsHere = map (p: { inherit (p) podSelector ports; }) (
            builtins.filter (p: p.namespace == scope.namespaceName) (gateway.out.backendPods or null)
          );
          # Return the pod port of a Service port, as a number when it is one.
          podPortOf =
            p:
            let
              target = p.targetPort or p.port;
            in
            if builtins.isString target && builtins.match "[0-9]+" target != null then
              lib.toInt target
            else
              target;
          # A pod can have more labels than its Service selects by. An entry
          # with such a label counts as one that does not cover the pod,
          # because the graph does not show it. A named port cannot be
          # compared with a number, so it counts as covered.
          covered =
            b:
            let
              entries = builtins.filter (
                entry:
                lib.all (label: (selectorOf b).${label} or null == entry.podSelector.${label}) (
                  builtins.attrNames entry.podSelector
                )
              ) podsHere;
              admits =
                port: entry: entry.ports == [ ] || !(builtins.isInt port) || builtins.elem port entry.ports;
            in
            entries != [ ] && lib.all (port: lib.any (admits port) entries) (map podPortOf (podPortsFor b));
          # A Service without a selector names no pods to compare.
          unreachableBackends =
            if (gateway.out.backendPods or null) == null then
              [ ]
            else
              builtins.filter (b: selectorOf b != { } && !(covered b)) backends;
        in
        if reachable != null && !(builtins.elem scope.namespaceName reachable) then
          scope.fail {
            message = "This instance is in namespace \"${scope.namespaceName}\", which the proxies of Gateway ${gw.namespace}/${gw.name} cannot reach (its `backendNamespaces` is ${builtins.toJSON reachable}). Every request through the instance's HTTPRoute would fail with status 503.";
            fix = "Add \"${scope.namespaceName}\" to `backendNamespaces` on the Gateway instance, or route this instance through another Gateway with `deps.gateway = ref.<namespace>.<instance>;`.";
          }
        else if unreachableBackends != [ ] then
          scope.fail (
            map (
              b:
              let
                labels = selectorOf b;
                ports = map podPortOf (podPortsFor b);
                numbers = builtins.filter builtins.isInt ports;
                entry = {
                  namespace = scope.namespaceName;
                  podSelector = labels;
                }
                // lib.optionalAttrs (numbers != [ ]) { ports = numbers; };
              in
              {
                message = "Kix found no `backendNamespaces` entry of Gateway ${gw.namespace}/${gw.name} that covers Service \"${b.svc.name}\" of this instance, which sends requests to pods labeled ${builtins.toJSON labels} on port ${
                  lib.concatMapStringsSep ", " toString ports
                }. The entries for namespace \"${scope.namespaceName}\" are ${builtins.toJSON podsHere}. Requests through the instance's HTTPRoute can fail with status 503.";
                fix = "Add `${
                  lib.generators.toPretty { multiline = false; } entry
                }` to `backendNamespaces` on the Gateway instance.";
              }
            ) unreachableBackends
          )
        else
          null;

      # Return the Service port a `paths` entry routes to.
      pathPort =
        p:
        let
          backendSvc = self.${p.service};
        in
        if (p.port or null) != null then
          p.port
        else if backendSvc ? out.port then
          builtins.fromJSON (builtins.unsafeDiscardStringContext backendSvc.out.port)
        else
          scope.fail {
            message = "kix.expose: the `paths` entry for Service part '${p.service}' omits `port`, and that Service does not set `out.port`, so Kix cannot determine the backend port.";
            fix = "Set `port = <number>;` on the `paths` entry, or set `outputs.port` on the Service.";
          };

      multiPathRules =
        let
          buildPath = p: {
            inherit (p) path;
            pathType = p.pathType or "Prefix";
            backend.service = {
              name = self.${p.service}.out.name;
              port.number = pathPort p;
            };
          };
        in
        map (host: {
          inherit host;
          http.paths = map buildPath paths;
        }) hosts;

      gatewayRules =
        if paths != null then
          map (p: {
            inherit (p) path;
            pathType = gatewayPathType scope.fail "kix.expose" (p.pathType or "Prefix");
            service = self.${p.service}.out.name;
            port = pathPort p;
            methods = p.methods or null;
          }) paths
        else
          [
            {
              path = "/";
              pathType = "PathPrefix";
              service = svc.out.name;
              port = resolveServicePort scope.fail "kix.expose" port svc;
            }
          ];

      # Under default-deny network policy, allow the ingress controller or
      # gateway data plane to reach each exposed backend on its target pod port.
      backends =
        if paths != null then
          map (p: {
            part = p.service;
            svc = self.${p.service};
            port = p.port or null;
          }) paths
        else
          [
            {
              part = service;
              inherit svc port;
            }
          ];

      # The pods that send requests to the backends, one entry per object this
      # call writes. `policyType` ends the names of their network policies,
      # and `pods` names them in warnings.
      gatewayRouter = {
        way = "gateway";
        policyType = "gateway";
        pods = "gateway's proxy pods";
        selector = gateway.out.podSelector or null;
        namespace = gateway.out.podNamespace or null;
        outside = false;
      };
      ingressRouter = {
        way = "ingress";
        policyType = "ingress-controller";
        pods = "ingress controller";
        selector = ingressNginx.out.podSelector or null;
        namespace = ingressNginx.out.podNamespace or null;
        outside = outsideRouter;
      };
      routers = lib.optional writesHTTPRoute gatewayRouter ++ lib.optional writesIngress ingressRouter;

      # A controller edge is an ingress-only policy. Where the cluster does
      # not enforce ingress, it would be the first ingress policy on the
      # backend and close it to every other client.
      wantsControllerEdge =
        hasExposure && scope.networkPolicyEnforcer != null && scope.networkPolicyEnforced.ingress;

      ingressEdgeWarnings =
        lib.optional (wantsControllerEdge && ingressRouter.selector == null && !outsideRouter)
          {
            rule = "library.routePolicyMissing";
            message =
              "Ingress '${name}': the ingress controller does not publish `out.podSelector` "
              + "and `out.podNamespace`, so Kix did not create a network policy allowing traffic "
              + "from the controller to the backend pods. Under default-deny ingress, requests "
              + "through this Ingress will time out. Set `out.podSelector` and `out.podNamespace` "
              + "on the ingress controller's `out` (in its package `root` or `kix.mkImport`), or "
              + "create a network policy outside Kix.";
          };
      gatewayEdgeWarnings =
        let
          gw = gateway.out.gatewayRef;
        in
        lib.optional (wantsControllerEdge && gatewayRouter.selector == null) {
          rule = "library.routePolicyMissing";
          message =
            "HTTPRoute ${scope.namespaceName}/${name}: Gateway ${gw.namespace}/${gw.name} does not "
            + "publish `out.podSelector` and `out.podNamespace`, so Kix did not create a network "
            + "policy allowing traffic from the gateway's proxy pods to the backend pods. Under "
            + "default-deny ingress, requests through this HTTPRoute will time out. Set "
            + "`out.podSelector` and `out.podNamespace` on the gateway's `out`, use a gateway "
            + "package that publishes them (`traefik` or `envoy-gateway`), or create a network "
            + "policy outside Kix.";
        };

      # A Service without a selector (ExternalName, or one backed by
      # EndpointSlices managed elsewhere) names no pods, and an empty
      # endpoint selector would admit the controller to every pod in the
      # namespace.
      selectorOf = b: b.svc.rawManifest.spec.selector or { };
      selectorlessBackends = builtins.filter (b: selectorOf b == { }) backends;
      selectorlessWarnings =
        router:
        lib.optional (wantsControllerEdge && router.selector != null && selectorlessBackends != [ ]) {
          rule = "library.routePolicyMissing";
          message =
            "Route ${scope.namespaceName}/${name}: no pod selector (`spec.selector`) is set on Service "
            + lib.concatMapStringsSep ", " (b: b.svc.name) selectorlessBackends
            + ", so Kix did not create a network policy allowing traffic from the "
            + router.pods
            + " to its endpoints. If those endpoints are pods under default-deny ingress, "
            + "requests will time out until you create a network policy outside Kix.";
        };

      # cert-manager answers an HTTP-01 challenge from solver pods it starts
      # in the Ingress's namespace, and the ingress controller forwards the
      # challenge request to them.
      acmeSolverSelector = if hasTls then clusterIssuer.out.http01SolverSelector or null else null;
      acmeSolverPort = 8089;

      # An issuer that is not the cluster-issuer package, such as a
      # kix.mkImport, does not say whether it solves HTTP-01.
      acmeUnknownWarnings =
        lib.optional (wantsControllerEdge && hasTls && !(clusterIssuer.out ? http01SolverSelector))
          {
            rule = "library.acmeSolverPolicyUnknown";
            message =
              "Ingress ${scope.namespaceName}/${name}: the `clusterIssuer` dependency does not set "
              + "`out.http01SolverSelector`, so Kix cannot tell whether it uses ACME HTTP-01 challenges "
              + "and did not create a network policy for cert-manager's solver pods. Under default-deny "
              + "ingress, HTTP-01 certificate challenges will fail unless TCP port 8089 is open from the "
              + "ingress controller to pods with label `acme.cert-manager.io/http01-solver=true` in this "
              + "namespace. On the `clusterIssuer` import or package, set `out.http01SolverSelector = "
              + "{ \"acme.cert-manager.io/http01-solver\" = \"true\"; };` for an HTTP-01 issuer (so Kix "
              + "creates that policy), or `out.http01SolverSelector = null;` otherwise.";
          };

      # The load balancer takes no certificate from cert-manager.
      issuerUnusedWarnings =
        lib.optional (outsideRouter && clusterIssuer != null && info.scheme == "http")
          (
            {
              rule = "library.clusterIssuerUnused";
              message =
                "Ingress ${scope.namespaceName}/${name} serves plain HTTP, although the instance has a "
                + "`clusterIssuer` dependency. Its load balancer runs outside the cluster and does not use "
                + "certificates from cert-manager.";
            }
            // lib.optionalAttrs (externalRouter ? httpsFix) { fix = externalRouter.httpsFix; }
          );

      # Attach `warnings` to the Ingress or the HTTPRoute they are about as
      # `_warnings`, which the instance collects into its warnings.
      withWarnings =
        warnings: resource:
        resource
        // {
          _warnings = (resource._warnings or [ ]) ++ ownWarnings warnings;
        };

      # Resolve the backend pod ports corresponding to the routed Service port.
      podPortsFor =
        b:
        let
          servicePort = resolveServicePort scope.fail "kix.expose" b.port b.svc;
          declared = b.svc.rawManifest.spec.ports or [ ];
          matched = builtins.filter (p: (p.port or null) == servicePort) declared;
        in
        if matched == [ ] then declared else matched;

      # Return the `kix.run/operand-of` annotation of Service `svc` as an
      # annotation set, empty when the Service has none. A policy that
      # selects the Service's pods carries the same annotation, because an
      # operator creates the same pods. The copy has no string context, so
      # the policy does not wait for the operand's resource.
      operandOfService =
        svc:
        let
          decl = svc.rawManifest.metadata.annotations.${kixKeys.operandOf} or null;
        in
        lib.optionalAttrs (decl != null) {
          ${kixKeys.operandOf} = builtins.unsafeDiscardStringContext decl;
        };

      controllerEdgeFor =
        router: b:
        scope.networkPolicyEnforcer.netpol.mkPolicy {
          mkResource = scope.mkResource;
          selector = selectorOf b;
          # A load balancer outside the cluster connects from its own
          # addresses, which Kix does not know, as for a LoadBalancer Service.
          ingress = [
            (
              if router.outside then
                scope.networkPolicyEnforcer.netpol.mkExternalIngressRule {
                  entities = [ "world" ];
                  ports = podPortsFor b;
                }
              else
                scope.networkPolicyEnforcer.netpol.mkCallerIngressRule {
                  callerSelector = router.selector;
                  callerNamespace = router.namespace;
                  ports = podPortsFor b;
                }
            )
          ];
          extraArgs = {
            # Use the Kubernetes Service name rather than the Nix part key,
            # which may be camelCase (such as `coreService`). A named route
            # adds its id, because two routes can reach one Service on
            # different ports. The id goes last and holds no '-', so the name
            # cannot equal a policy name built for another Service.
            name = "${b.svc.name}-from-${router.policyType}${lib.optionalString (route != null) "-${route}"}";
            labels.${kixKeys.policyType} = router.policyType;
            annotations = operandOfService b.svc;
            # Attach the policy to the Service so it is included in the built
            # resource graph even though `spec.selector` has no string context.
            extraDeps = [ b.svc ];
          };
        };

      # Reference the external HTTPRoute CRD so the route is ordered after it.
      # The gateway controller that reconciles the route belongs to the
      # gateway's own package.
      routeCrd = scope.mkCRDRef {
        group = "gateway.networking.k8s.io";
        kind = "HTTPRoute";
        plural = "httproutes";
        version = "v1";
        controller = null;
      };

      acmeSolverEdge = scope.networkPolicyEnforcer.netpol.mkPolicy {
        mkResource = scope.mkResource;
        selector = acmeSolverSelector;
        ingress = [
          (scope.networkPolicyEnforcer.netpol.mkCallerIngressRule {
            callerSelector = ingressRouter.selector;
            callerNamespace = ingressRouter.namespace;
            ports = [
              {
                port = acmeSolverPort;
                protocol = "TCP";
              }
            ];
          })
        ];
        extraArgs = {
          name = "${name}-acme-solver-from-ingress-controller";
          labels.${kixKeys.policyType} = "ingress-controller";
          # cert-manager starts the solver pods for the Ingress this call
          # builds, so the Ingress is the resource that stands for them.
          annotations.${kixKeys.operandOf} = "networking.k8s.io/Ingress/${name}";
          extraDeps = [ ];
        };
      };

      # Return the name of the part that holds the Ingress or the HTTPRoute.
      partFor = way: if way == info.via then routePart else "${routePart}Secondary";

      controllerEdgeParts = lib.mergeAttrsList (
        map (
          router:
          lib.optionalAttrs (wantsControllerEdge && (router.selector != null || router.outside)) (
            builtins.listToAttrs (
              map (b: {
                name = "${partFor router.way}-netpol-${b.part}";
                # The part names must not read the Services, which are parts
                # of the same instance, so a selectorless backend's part is
                # null rather than absent.
                value = if selectorOf b == { } then null else controllerEdgeFor router b;
              }) backends
            )
          )
        ) routers
        ++ lib.optional (
          wantsControllerEdge
          && (ingressRouter.selector != null || outsideRouter)
          && acmeSolverSelector != null
        ) { "${routePart}-netpol-acme-solver" = acmeSolverEdge; }
      );

      # Reading `info.listener` runs the listener check even when no consumer
      # reads `exposure.url`, or the URL comes from the Ingress.
      httpRouteResource =
        builtins.seq info.listener (builtins.deepSeq (map (l: l.scheme or null) extraHostListeners)) (
          scope.mkCR routeCrd (
            let
              annotations = annotationsFor "gateway";
            in
            mkHTTPRoute {
              inherit
                name
                extraHosts
                extraRules
                ;
              filters = ruleFilters;
              host = effectiveHost;
              parentRef = builtins.seq _reachCheck gateway.out.gatewayRef;
              timeouts = if effectiveTimeouts == { } then null else effectiveTimeouts;
              rules = gatewayRules;
            }
            // lib.optionalAttrs (annotations != { }) { inherit annotations; }
            // orderFor "gateway"
          )
        )
        |> withWarnings (
          info.warnings
          ++ extraHostWarnings
          ++ accessWarnings
          ++ gatewayEdgeWarnings
          ++ selectorlessWarnings gatewayRouter
        );

      ingressResource =
        (
          if paths != null then
            {
              apiVersion = "networking.k8s.io/v1";
              kind = "Ingress";
              inherit name;
              annotations = annotationsFor "ingress";
              spec = {
                inherit ingressClassName;
                rules = multiPathRules;
              }
              // lib.optionalAttrs hasTls {
                tls = [
                  {
                    inherit hosts;
                    secretName = tlsSecretName;
                  }
                ];
              };
            }
          else
            svc
            |> ingress.fromService ({
              inherit name;
              host = effectiveHost;
              className = ingressClassName;
              tls = lib.optional hasTls {
                inherit hosts;
                secretName = tlsSecretName;
              };
              annotations = annotationsFor "ingress";
              port = resolveServicePort scope.fail "kix.expose" port svc;
            })
            # One rule per hostname, each with the same paths.
            |> (
              ing:
              ing
              // {
                spec = ing.spec // {
                  rules = lib.concatMap (host: map (rule: rule // { inherit host; }) ing.spec.rules) hosts;
                };
              }
            )
        )
        // orderFor "ingress"
        |> (if hasTls then clusterIssuer.out.withCert else lib.id)
        |> scope.mkResource
        |> withWarnings (
          ingressEdgeWarnings
          ++ selectorlessWarnings ingressRouter
          ++ acmeUnknownWarnings
          ++ issuerUnusedWarnings
        );

      resourceFor = way: if way == "gateway" then httpRouteResource else ingressResource;
    in
    # Refuse an invalid route id first, so the K4565 fix never names a part
    # built from it.
    if !validRoute then
      routeRefusal
    else if removedArgs != [ ] then
      let
        argList = sep: lib.concatMapStringsSep sep (a: "`${a}`") removedArgs;
        shown =
          a: if builtins.isString exposeArgs.${a} then "`${a} = \"${exposeArgs.${a}}\"`" else "`${a}`";
        # List the part references the reader must rename, for example
        # "`self.web` to `self.route`". An argument the call did not pass
        # had its old default name, which also changes on a named route. A
        # name that already equals the new one needs no rename.
        changeRefs =
          sep: newRoute: newExposure:
          let
            renames =
              lib.concatMap
                (
                  a:
                  let
                    old = exposeArgs.${a} or (if a == "partName" then "route" else "exposure");
                    new = if a == "partName" then newRoute else newExposure;
                  in
                  lib.optional (
                    builtins.isString old && old != new
                  ) "`self.${lib.strings.escapeNixIdentifier old}` to `self.${new}`"
                )
                [
                  "partName"
                  "exposurePart"
                ];
          in
          lib.optionalString (renames != [ ]) "${sep}change ${lib.concatStringsSep " and " renames}";
      in
      scope.fail {
        id = "K4565";
        message = "kix.expose no longer takes ${argList " or "}, but this call passes ${
          lib.concatMapStringsSep " and " shown removedArgs
        }.";
        fix =
          if route != null then
            "Remove ${argList " and "} from this call${changeRefs " and " "${route}Route" "${route}Exposure"}."
          else
            "If this is the package's first or only `kix.expose` call, remove ${argList " and "}${
              changeRefs " and " "route" "exposure"
            }. If it is a second `kix.expose` call, replace ${argList " and "} with a route id such as `route = \"admin\";`${
              changeRefs ", " "adminRoute" "adminExposure"
            }${
              if changeRefs "" "adminRoute" "adminExposure" == "" then " and" else ", and"
            } add `options.admin.ingress = kix.options.ingress;` to the package.";
      }
    else if missingSettings then
      scope.fail {
        message = "kix.expose: route \"${route}\" reads its settings from `${optionPath}`, but the package does not declare `options.${optionPath}`.";
        fix = "Add `options.${optionPath} = kix.options.ingress;` to the package.";
      }
    else if info.primaryCheck != null then
      info.primaryCheck
    else if _modeCheck == null && _ingressCheck != null then
      _ingressCheck
    else if dnsControllerCheck != null then
      dnsControllerCheck
    else
      builtins.seq _modeCheck (builtins.seq settings) (
        controllerEdgeParts
        // lib.optionalAttrs writesHTTPRoute {
          "${routePart}Crd" = routeCrd;
        }
        // lib.optionalAttrs writesBoth {
          "${routePart}Secondary" = resourceFor (if info.via == "gateway" then "ingress" else "gateway");
        }
        // {
          # Tag the record with `_type` so part walkers (`collectTypedAttrs` in
          # `eval/helpers.nix`) do not descend into it and force `url`.
          ${exposureAttr} = {
            _type = "kix-exposure";
            inherit (info)
              via
              host
              scheme
              url
              urlOrNull
              writesIngress
              writesHTTPRoute
              ;
          };

          ${routePart} = if hasExposure then resourceFor info.via else null;
        }
      );
}
