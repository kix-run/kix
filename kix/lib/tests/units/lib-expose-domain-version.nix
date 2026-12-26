# Tests for the kix.expose exposure record and Gateway listener matching,
# build-entry part collisions, helm-dag pickRoot, the cluster domain in
# subscopes, core/version.nix and the version checks in meta.nix, and the
# architecture.noClusterDomainLiteral rule.

{
  lib,
  kixlib,
  eval,
  mkCluster,
  manifests,
  ofKind,
  namesOf,
  byName,
  evalFails,
  netpolOn,
  kixKeys,
  ...
}:

let
  versions = import ../../core/version.nix { inherit lib; };
  helmDag = import ../../helm-dag.nix { inherit lib; };
  normalize = import ../../core/normalize.nix { inherit lib; };
  rules = import ../../rules/architecture.nix { inherit lib; };
  envoyGatewayPackage = import ../../../packages/experimental/envoy-gateway;
  # envoy-gateway needs the Gateway API CRDs and its controller, which
  # lives in the Gateway's namespace. Other gateways ignore them.
  gatewayApiInstance.instances.gatewayapi.gateway-api.package =
    import ../../../packages/experimental/gateway-api;
  controllerIn = ns: {
    instances.${ns}.envoy-gateway-controller.package =
      import ../../../packages/experimental/envoy-gateway-controller;
  };

  # A web Deployment and Service exposed through kix.expose. The Deployment
  # reads the record's `urlField` of the same instance into PUBLIC_URL.
  mkWebPackage =
    {
      exposeArgs ? { },
      extraEntries ? [ ],
      urlField ? "url",
    }:
    {
      meta.version = "test";
      options.ingress.host = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
      };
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
                    {
                      name = "web";
                      image = "web:1";
                      ports = [
                        {
                          name = "http";
                          containerPort = 8080;
                        }
                      ];
                      env = kix.mkEnvVars { PUBLIC_URL = self.exposure.${urlField}; };
                    }
                  ];
                };
              };
            };
            service = self.deployment |> kix.service.fromWorkload { name = "web"; } |> scope.mkResource;
            root = self.service;
          }
        )
        (kixlib.expose ({ service = "service"; } // exposeArgs))
      ]
      ++ extraEntries;
    };

  stubIngressNginx = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        class = scope.mkClusterResource {
          apiVersion = "networking.k8s.io/v1";
          kind = "IngressClass";
          name = "nginx";
          spec.controller = "k8s.io/ingress-nginx";
        };
        root = {
          resource = self.class;
          out.ingressClassName = self.class.out.name;
        };
      };
  };

  stubClusterIssuer = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "issuer";
        };
        root = {
          resource = self.cm;
          out.withCert = lib.id;
        };
      };
  };

  # Builds a cluster with the web app in `appNs` and the given exposure
  # instances; `deps` names which of them the app is wired to.
  mkExposeCluster =
    {
      app ? mkWebPackage { },
      appNs ? "appns",
      appConfig ? { },
      gatewayConfig ? null,
      gatewayNs ? "gwns",
      gatewayPackage ? envoyGatewayPackage,
      ingress ? false,
      ingressPackage ? stubIngressNginx,
      issuer ? false,
      issuerPackage ? stubClusterIssuer,
      domain ? "example.test",
      build ? mkCluster,
    }:
    build (
      [
        (
          { ref, ... }:
          {
            cluster.domain = domain;
            instances.${appNs}.web = {
              package = app;
              config = appConfig;
              deps =
                lib.optionalAttrs (gatewayConfig != null) { gateway = ref.${gatewayNs}.gateway; }
                // lib.optionalAttrs ingress { ingressNginx = ref.ingressns.ingress-nginx; }
                // lib.optionalAttrs issuer { clusterIssuer = ref.issuerns.issuer; };
            };
          }
        )
      ]
      ++ lib.optional (gatewayConfig != null) gatewayApiInstance
      ++ lib.optional (gatewayConfig != null) (controllerIn gatewayNs)
      ++ lib.optional (gatewayConfig != null) {
        instances.${gatewayNs}.gateway = {
          package = gatewayPackage;
        }
        // lib.optionalAttrs (gatewayConfig != { }) { config = gatewayConfig; };
      }
      ++ lib.optional ingress { instances.ingressns.ingress-nginx.package = ingressPackage; }
      ++ lib.optional issuer { instances.issuerns.issuer.package = issuerPackage; }
    );

  recordOf =
    {
      cluster,
      appNs ? "appns",
      part ? "exposure",
    }:
    cluster.instances.${appNs}.web.raw.${part};

  publicUrlEnv =
    cluster:
    let
      d = byName "web" (ofKind "Deployment" (manifests cluster));
      env = (builtins.head d.spec.template.spec.containers).env or [ ];
    in
    (lib.findFirst (e: e.name == "PUBLIC_URL") { value = null; } env).value;

  urlFor =
    args:
    (recordOf {
      cluster = mkExposeCluster args;
      appNs = args.appNs or "appns";
    }).url;

  httpAll = {
    name = "http";
    port = 80;
    protocol = "HTTP";
    allowedRoutes.namespaces.from = "All";
  };
  httpsAll = {
    name = "https";
    port = 443;
    protocol = "HTTPS";
    tls.certificateRefs = [ { name = "wildcard-tls"; } ];
    allowedRoutes.namespaces.from = "All";
  };

  # The evaluator loaded so that `kix.fail` returns `{ thrown = ...; }`,
  # with the full text of the error.
  caughtLib = import ../caught.nix { inherit lib; };
  evalCaught = caughtLib.loadCaughtFull ../../eval {
    inherit lib;
    k8s = import ../../core { inherit lib; };
    self = ../../../..;
    kixlib = caughtLib.loadCaughtFull ../../vocab { inherit lib; };
  };
  mkClusterCaught =
    modules:
    evalCaught.buildCluster {
      name = "test";
      inherit modules;
    };

  # An ingress controller that publishes no out.ingressClassName.
  classlessIngress = stubIngressNginx // {
    build =
      { self, scope, ... }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "controller";
        };
        root = self.cm;
      };
  };

  # The web app with `kix.expose` taken from the build's own `kix`, so the
  # caught evaluator renders its errors.
  webWithOwnExpose = (mkWebPackage { }) // {
    build = [
      (builtins.head (mkWebPackage { }).build)
      (
        {
          self,
          config,
          clusterConfig,
          scope,
          lib,
          kix,
          ingressNginx ? null,
          ...
        }@args:
        kix.expose { service = "service"; } args
      )
    ];
  };

  # A web app with two routes: `web` reads `ingress` and routes to
  # `service`, and `web-<route>` reads `<route>.ingress` and routes to
  # `adminService`.
  mkTwoRoutePackage =
    {
      route ? "admin",
      adminOptions ? true,
      secondExpose ? kixlib.expose {
        service = "adminService";
        inherit route;
      },
    }:
    {
      meta.version = "test";
      options = {
        ingress = kixlib.options.ingress;
      }
      // lib.optionalAttrs adminOptions { ${route}.ingress = kixlib.options.ingress; };
      build = [
        (
          {
            self,
            scope,
            kix,
            ...
          }@args:
          (builtins.head (mkWebPackage { }).build) args
          // {
            adminService =
              self.deployment |> kix.service.fromWorkload { name = "web-admin"; } |> scope.mkResource;
          }
        )
        (kixlib.expose { service = "service"; })
        secondExpose
      ];
    };

  # A web app whose Service has two ports, `http` (80) on the first route
  # and `admin` (9090) on the `admin` route.
  twoPortPackage = {
    meta.version = "test";
    options = {
      ingress = kixlib.options.ingress;
      admin.ingress = kixlib.options.ingress;
    };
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
                  {
                    name = "web";
                    image = "web:1";
                    ports = [
                      {
                        name = "http";
                        containerPort = 8080;
                      }
                      {
                        name = "admin";
                        containerPort = 9090;
                      }
                    ];
                  }
                ];
              };
            };
          };
          service = scope.mkResource {
            apiVersion = "v1";
            kind = "Service";
            name = "web";
            spec = {
              selector = scope.selectorLabels;
              ports = [
                {
                  name = "http";
                  port = 80;
                  targetPort = 8080;
                }
                {
                  name = "admin";
                  port = 9090;
                  targetPort = 9090;
                }
              ];
            };
          };
          root = self.service;
        }
      )
      (kixlib.expose {
        service = "service";
        port = 80;
      })
      (kixlib.expose {
        service = "service";
        route = "admin";
        port = 9090;
      })
    ];
  };

  # Settings that differ between the two routes, so each route shows
  # which option set it read.
  twoRouteConfig = {
    ingress = {
      annotations.first = "1";
      timeouts.request = "10s";
    };
    admin.ingress = {
      host = "admin.example.test";
      annotations.second = "2";
    };
  };

  # An ingress controller and a cluster issuer that publish what the
  # controller and ACME solver network policies need.
  selectingIngressNginx = stubIngressNginx // {
    build =
      { self, scope, ... }@args:
      let
        built = stubIngressNginx.build args;
      in
      built
      // {
        root = built.root // {
          out = built.root.out // {
            podSelector."app.kubernetes.io/name" = "ingress-nginx";
            podNamespace = "ingressns";
          };
        };
      };
  };
  solvingIssuer = stubClusterIssuer // {
    build =
      { self, scope, ... }@args:
      let
        built = stubClusterIssuer.build args;
      in
      built
      // {
        root = built.root // {
          out = built.root.out // {
            http01SolverSelector."acme.cert-manager.io/http01-solver" = "true";
          };
        };
      };
  };
  # Build an Ingress cluster with TLS and network policy enforced.
  mkPolicyIngressCluster =
    args:
    mkExposeCluster (
      {
        ingress = true;
        issuer = true;
        ingressPackage = selectingIngressNginx;
        issuerPackage = solvingIssuer;
        build = modules: mkCluster (modules ++ [ netpolOn ]);
      }
      // args
    );

  # The web app with the whole `kix.options.ingress` set, for an instance
  # that has an Ingress and an HTTPRoute at the same time.
  mkMovingApp =
    exposeArgs:
    mkWebPackage { inherit exposeArgs; }
    // {
      options.ingress = kixlib.options.ingress;
    };
  # Build it with both dependencies, a cluster issuer, and network policy.
  # The Gateway listens on HTTPS port 8443, so the two URLs differ.
  mkBothCluster =
    {
      ingress ? { },
      exposeArgs ? { },
      ...
    }@args:
    mkPolicyIngressCluster (
      {
        app = mkMovingApp exposeArgs;
        appConfig = { inherit ingress; };
        gatewayConfig.listeners = [ (httpsAll // { port = 8443; }) ];
      }
      // removeAttrs args [
        "ingress"
        "exposeArgs"
      ]
    );
  dnsControllerKeys = [
    "external-dns.kubernetes.io/controller"
    "external-dns.alpha.kubernetes.io/controller"
  ];
  # The refusal of a `kix.expose` call, read as a record, for an instance
  # with the dependencies in `deps`.
  refusalOf =
    {
      deps,
      ingress,
      exposeArgs ? { },
    }:
    kixlib.expose ({ service = "service"; } // exposeArgs) (
      {
        self = { };
        config = { inherit ingress; };
        clusterConfig.cluster.domain = "example.test";
        scope = {
          fail = e: e;
          instanceName = "web";
          namespaceName = "appns";
        };
        inherit lib;
      }
      // deps
    );
  bothDeps = {
    ingressNginx.out.ingressClassName = "nginx";
    gateway.out = {
      gatewayRef = {
        name = "gateway";
        namespace = "gwns";
      };
      listeners = [ httpAll ];
    };
  };
  failsWith = args: !(builtins.tryEval (builtins.deepSeq (urlFor args) true)).success;
  fails = v: !(builtins.tryEval (builtins.deepSeq v true)).success;

  # A kix.mkImport gateway: out.gatewayRef and no listeners.
  importedGateway = eval.mkImport {
    out.gatewayRef = {
      name = "shared";
      namespace = "gwns";
    };
  };

  # Cluster-level rule check with the given domain.
  domainRule =
    domain: resources:
    let
      rule = rules.noClusterDomainLiteral;
      ctx = {
        allResources = resources;
        clusterConfig.clusterDomain = domain;
      };
    in
    if rule.appliesTo ctx then rule.check ctx else [ ];

  configMapWith = value: {
    apiVersion = "v1";
    kind = "ConfigMap";
    metadata = {
      name = "cfg";
      namespace = "app";
    };
    data.url = value;
  };

  # A package with meta constraints, and a dependency reporting `depVersion`.
  versionedDep = depVersion: {
    meta.version = depVersion;
    build =
      { self, scope, ... }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "dep";
        };
        root = self.cm;
      };
  };
  constrained = metaExtra: {
    meta = {
      version = "test";
    }
    // metaExtra;
    build =
      {
        self,
        scope,
        dep ? null,
        ...
      }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "constrained";
        };
        root = self.cm;
      };
  };
  diagnosticsOf =
    {
      metaExtra,
      depVersion ? null,
      k8sVersion ? null,
    }:
    let
      cluster = mkCluster (
        [
          (
            { ref, ... }:
            {
              inherit k8sVersion;
              instances.app.consumer = {
                package = constrained metaExtra;
              }
              // lib.optionalAttrs (depVersion != null) { deps.dep = ref.app.dep; };
            }
          )
        ]
        ++ lib.optional (depVersion != null) { instances.app.dep.package = versionedDep depVersion; }
      );
    in
    cluster.instances.app.consumer._diagnostics;
  hasWarning =
    infix: diag:
    builtins.any (w: lib.hasInfix infix w.message) diag.warnings && diag.failedAssertions == [ ];
  # A failed meta assertion fails the cluster before its diagnostics can be
  # read.
  diagnosticsFail = args: !(builtins.tryEval (builtins.deepSeq (diagnosticsOf args) true)).success;
  metaLib = import ../../meta.nix { inherit lib; };
  staticAssertions =
    { packageMeta, depVersion }:
    (metaLib.checkMetaStatic {
      inherit packageMeta;
      instanceName = "consumer";
      namespaceName = "app";
      clusterConfig.k8sVersion = null;
      resolvedDepMeta.dep.targets = [ { instance._meta.version = depVersion; } ];
      resolutionIndex.byKey = { };
    }).assertions;

  mkWorkload = kind: name: {
    inherit kind name;
  };
  pickFails = rs: !(builtins.tryEval (helmDag.pickRoot "rel" rs)).success;
in
{
  # The record: ingress with a cluster-issuer is https, without one http.
  # The Deployment of the same instance reads it without recursion.
  lib-expose-domain-version-record-ingress =
    let
      withIssuer = mkExposeCluster {
        ingress = true;
        issuer = true;
      };
      plain = mkExposeCluster { ingress = true; };
      r1 = recordOf { cluster = withIssuer; };
      r2 = recordOf { cluster = plain; };
    in
    (
      r1 == {
        _type = "kix-exposure";
        via = "ingress";
        host = "web.example.test";
        scheme = "https";
        url = "https://web.example.test";
        urlOrNull = "https://web.example.test";
        writesIngress = true;
        writesHTTPRoute = false;
      }
      && r2.url == "http://web.example.test"
      && publicUrlEnv withIssuer == "https://web.example.test"
      && publicUrlEnv plain == "http://web.example.test"
    )
    || throw "record (ingress): ${builtins.toJSON r1} / ${builtins.toJSON r2}";

  # With nothing wired, or no host, there is no route: `urlOrNull` is null
  # and reading `url` fails, also from a Deployment of the instance.
  lib-expose-domain-version-record-nothing-wired =
    let
      lenient = mkWebPackage { urlField = "urlOrNull"; };
      cluster = mkExposeCluster { app = lenient; };
      r = recordOf { inherit cluster; };
      noHost = recordOf {
        cluster = mkExposeCluster {
          app = lenient;
          ingress = true;
          domain = null;
        };
      };
    in
    (
      removeAttrs r [ "url" ] == {
        _type = "kix-exposure";
        via = null;
        host = null;
        scheme = null;
        urlOrNull = null;
        writesIngress = false;
        writesHTTPRoute = false;
      }
      && fails r.url
      && publicUrlEnv cluster == null
      && cluster.instances.appns.web.raw.route == null
      && noHost.via == null
      && noHost.urlOrNull == null
      && fails noHost.url
      && evalFails (mkExposeCluster { })
    )
    || throw "record with nothing wired: ${builtins.toJSON (removeAttrs r [ "url" ])}";

  lib-expose-domain-version-record-both-wired-fails = failsWith {
    ingress = true;
    gatewayConfig.listeners = [ httpAll ];
  };

  lib-expose-domain-version-record-config-host-wins =
    let
      r = recordOf {
        cluster = mkExposeCluster {
          ingress = true;
          appConfig.ingress.host = "app.other.test";
        };
      };
    in
    r.url == "http://app.other.test" || throw "config.ingress.host: ${builtins.toJSON r}";

  # deriveHost = false: with cluster.domain and an ingress controller but no
  # config.ingress.host there is no route and no error; with a host the
  # route renders. The default (deriveHost = true) still derives
  # <instance>.<cluster.domain>.
  lib-expose-domain-version-derive-host-off =
    let
      app = mkWebPackage {
        exposeArgs.deriveHost = false;
        urlField = "urlOrNull";
      };
      noHost = mkExposeCluster {
        inherit app;
        ingress = true;
      };
      noHostGateway = mkExposeCluster {
        inherit app;
        gatewayConfig.listeners = [ httpAll ];
      };
      withHost = mkExposeCluster {
        inherit app;
        ingress = true;
        appConfig.ingress.host = "app.other.test";
      };
      derived = mkExposeCluster { ingress = true; };
      rNoHost = recordOf { cluster = noHost; };
      rWithHost = recordOf { cluster = withHost; };
      ingressHosts =
        cluster: map (i: (builtins.head i.spec.rules).host) (ofKind "Ingress" (manifests cluster));
    in
    (
      rNoHost.via == null
      && rNoHost.host == null
      && rNoHost.urlOrNull == null
      && fails rNoHost.url
      && noHost.instances.appns.web.raw.route == null
      && ofKind "Ingress" (manifests noHost) == [ ]
      && publicUrlEnv noHost == null
      && (recordOf { cluster = noHostGateway; }).via == null
      && ofKind "HTTPRoute" (manifests noHostGateway) == [ ]
      && rWithHost.via == "ingress"
      && rWithHost.url == "http://app.other.test"
      && ingressHosts withHost == [ "app.other.test" ]
      && (recordOf { cluster = derived; }).url == "http://web.example.test"
      && ingressHosts derived == [ "web.example.test" ]
    )
    || throw "deriveHost = false: ${builtins.toJSON (removeAttrs rNoHost [ "url" ])} / ${
      builtins.toJSON (removeAttrs rWithHost [ "url" ])
    }";

  # A call without `route` builds the parts `route` and `exposure`. A call
  # with `route = "admin"` builds `adminRoute` and `adminExposure`, and
  # in Gateway mode `routeCrd` and `adminRouteCrd`.
  lib-expose-domain-version-part-names =
    let
      defaults = mkExposeCluster { ingress = true; };
      twoRoutes = mkExposeCluster {
        ingress = true;
        app = mkTwoRoutePackage { };
      };
      twoRoutesGateway = mkExposeCluster {
        app = mkTwoRoutePackage { };
        gatewayConfig.listeners = [ httpAll ];
      };
      rawDefault = defaults.instances.appns.web.raw;
      rawTwo = twoRoutes.instances.appns.web.raw;
      rawGateway = twoRoutesGateway.instances.appns.web.raw;
    in
    (
      rawDefault ? route
      && rawDefault ? exposure
      && !(rawDefault ? ingress)
      && publicUrlEnv defaults == "http://web.example.test"
      && rawTwo ? route
      && rawTwo ? exposure
      && rawTwo ? adminRoute
      && rawTwo ? adminExposure
      && rawTwo.adminExposure.url == "http://web-admin.example.test"
      && rawGateway ? routeCrd
      && rawGateway ? adminRouteCrd
    )
    || throw "part names: ${builtins.toJSON (builtins.attrNames rawDefault)} / ${builtins.toJSON (builtins.attrNames rawTwo)}";

  # `partName` and `exposurePart` were removed. Passing either, even as
  # null, fails the build with the id of the change record. An invalid
  # route id in the same call fails first, so the fix never names a part
  # built from it. The test passes a `scope.fail` that returns the error,
  # so its fields can be read. The control builds the same package without
  # them.
  lib-expose-removed-part-arguments =
    let
      refusalFor =
        args:
        kixlib.expose ({ service = "service"; } // args) {
          self = { };
          config = { };
          clusterConfig = { };
          scope.fail = e: e;
          inherit lib;
        };
      partName = refusalFor { partName = "web"; };
      withRoute = refusalFor {
        partName = "web";
        route = "admin";
      };
      exposurePart = refusalFor { exposurePart = null; };
      partNameRoute = refusalFor { partName = "route"; };
      notIdentifier = refusalFor { partName = "web.ui"; };
      invalidRoute = refusalFor {
        partName = "web";
        route = "a-b";
      };
      both = refusalFor {
        partName = "web";
        exposurePart = "webExposure";
      };
      clusterWith =
        exposeArgs:
        mkExposeCluster {
          ingress = true;
          app = mkWebPackage { inherit exposeArgs; };
        };
    in
    (
      partName.id == "K4565"
      && lib.hasInfix "no longer takes `partName`, but this call passes `partName = \"web\"`." partName.message
      && lib.hasInfix "If this is the package's first or only `kix.expose` call, remove `partName` and change `self.web` to `self.route`. If it is a second `kix.expose` call, replace" partName.fix
      && lib.hasInfix "replace `partName` with a route id such as `route = \"admin\";`, change `self.web` to `self.adminRoute` and `self.exposure` to `self.adminExposure`, and add `options.admin.ingress = kix.options.ingress;` to the package." partName.fix
      && lib.hasInfix "replace `exposurePart` with a route id such as `route = \"admin\";`, change `self.route` to `self.adminRoute`, and add" exposurePart.fix
      &&
        withRoute.fix
        == "Remove `partName` from this call and change `self.web` to `self.adminRoute` and `self.exposure` to `self.adminExposure`."
      && lib.hasInfix "`kix.expose` call, remove `partName`. If it is a second" partNameRoute.fix
      && lib.hasInfix "change `self.route` to `self.adminRoute` and `self.exposure` to `self.adminExposure`, and add" partNameRoute.fix
      && lib.hasInfix "change `self.\"web.ui\"` to `self.route`." notIdentifier.fix
      && !(invalidRoute ? id)
      && lib.hasInfix "route \"a-b\" is not a valid route id." invalidRoute.message
      && exposurePart.id == "K4565"
      && lib.hasInfix "no longer takes `exposurePart`" exposurePart.message
      && lib.hasInfix "`partName` or `exposurePart`, but this call passes `partName = \"web\"` and `exposurePart = \"webExposure\"`." both.message
      && lib.hasInfix "change `self.web` to `self.route` and `self.webExposure` to `self.exposure`." both.fix
      && evalFails (clusterWith {
        partName = "web";
      })
      && evalFails (clusterWith {
        exposurePart = "webExposure";
      })
      && !(evalFails (clusterWith { }))
    )
    || throw "removed arguments: ${
      builtins.toJSON [
        partName
        exposurePart
        partNameRoute
        notIdentifier
        invalidRoute
      ]
    }";

  # A second kix.expose with default names collides on `route` and
  # `exposure`.
  lib-expose-domain-version-two-exposes-collide = evalFails (mkExposeCluster {
    ingress = true;
    app = mkWebPackage { extraEntries = [ (kixlib.expose { service = "service"; }) ]; };
  });

  # One instance publishes two routes. The `admin` route takes its resource
  # names from `web-admin` and its settings from `admin.ingress`, in
  # Ingress mode with TLS and network policy.
  lib-expose-second-route-ingress =
    let
      cluster = mkPolicyIngressCluster {
        app = mkTwoRoutePackage { };
        appConfig = twoRouteConfig;
      };
      ms = manifests cluster;
      ingresses = ofKind "Ingress" ms;
      web = byName "web" ingresses;
      admin = byName "web-admin" ingresses;
      hostsOf = i: map (r: r.host) i.spec.rules;
      secretOf = i: (builtins.head i.spec.tls).secretName;
      annotationsOf = i: i.metadata.annotations or { };
      policies = namesOf (ofKind "CiliumNetworkPolicy" ms);
      raw = cluster.instances.appns.web.raw;
    in
    (
      builtins.length ingresses == 2
      && hostsOf web == [ "web.example.test" ]
      && hostsOf admin == [ "admin.example.test" ]
      && secretOf web == "web-tls"
      && secretOf admin == "web-admin-tls"
      && (annotationsOf web).first or null == "1"
      && !((annotationsOf web) ? second)
      && (annotationsOf admin).second or null == "2"
      && !((annotationsOf admin) ? first)
      && builtins.elem "web-acme-solver-from-ingress-controller" policies
      && builtins.elem "web-admin-acme-solver-from-ingress-controller" policies
      && raw.exposure.url == "https://web.example.test"
      && raw.adminExposure.url == "https://admin.example.test"
    )
    || throw "second route (ingress): ${
      builtins.toJSON (map (i: i.metadata // { inherit (i) spec; }) ingresses)
    } / policies ${builtins.toJSON policies}";

  # The same two routes through a Gateway: two HTTPRoutes, each with its
  # own host, annotations, and timeouts. The second route's host is derived
  # from its name when its option set gives none.
  lib-expose-second-route-gateway =
    let
      build =
        appConfig:
        mkExposeCluster {
          app = mkTwoRoutePackage { };
          inherit appConfig;
          gatewayConfig.listeners = [ httpAll ];
        };
      cluster = build twoRouteConfig;
      derived = build (removeAttrs twoRouteConfig [ "admin" ]);
      routes = c: ofKind "HTTPRoute" (manifests c);
      web = byName "web" (routes cluster);
      admin = byName "web-admin" (routes cluster);
      timeoutsOf = r: (builtins.head r.spec.rules).timeouts or null;
      annotationsOf = r: r.metadata.annotations or { };
      raw = cluster.instances.appns.web.raw;
    in
    (
      builtins.length (routes cluster) == 2
      && web.spec.hostnames == [ "web.example.test" ]
      && admin.spec.hostnames == [ "admin.example.test" ]
      && timeoutsOf web == { request = "10s"; }
      && timeoutsOf admin == null
      && (annotationsOf web).first or null == "1"
      && !((annotationsOf web) ? second)
      && (annotationsOf admin).second or null == "2"
      && !((annotationsOf admin) ? first)
      && raw.exposure.url == "http://web.example.test"
      && raw.adminExposure.url == "http://admin.example.test"
      && (byName "web-admin" (routes derived)).spec.hostnames == [ "web-admin.example.test" ]
    )
    || throw "second route (gateway): ${
      builtins.toJSON (map (r: r.metadata // { inherit (r) spec; }) (routes cluster))
    }";

  # A call with default arguments keeps the instance name and the
  # `ingress` option set: the same Ingress, TLS Secret, and solver policy
  # names, and the same manifests as passing those defaults explicitly. A
  # package with no ingress options still gets a route.
  lib-expose-second-route-defaults-unchanged =
    let
      explicit = mkWebPackage {
        exposeArgs = {
          route = null;
        };
      };
      noOptions = removeAttrs (mkWebPackage { }) [ "options" ];
      cluster = mkPolicyIngressCluster { };
      ms = manifests cluster;
      ingress = byName "web" (ofKind "Ingress" ms);
    in
    (
      namesOf (ofKind "Ingress" ms) == [ "web" ]
      && (builtins.head ingress.spec.tls).secretName == "web-tls"
      && builtins.elem "web-acme-solver-from-ingress-controller" (
        namesOf (ofKind "CiliumNetworkPolicy" ms)
      )
      &&
        manifests (mkPolicyIngressCluster {
          app = explicit;
        }) == ms
      &&
        (recordOf {
          cluster = mkExposeCluster {
            app = noOptions;
            ingress = true;
          };
        }).url == "http://web.example.test"
    )
    || throw "defaults: ${builtins.toJSON ingress}";

  # An ingress controller without `out.externalRouter` may never write the
  # status of an Ingress, so the Ingress carries no rule that waits for it.
  lib-expose-in-cluster-ingress-has-no-readiness-rule =
    let
      ingress = byName "web" (ofKind "Ingress" (manifests (mkPolicyIngressCluster { })));
    in
    !(ingress.metadata.annotations ? ${kixKeys.readiness})
    || throw "readiness rule on an Ingress of an in-cluster controller: ${builtins.toJSON ingress.metadata.annotations}";

  # A named route whose `<route>.ingress` options the package does not
  # declare fails the build, also when nothing routes to the instance. The
  # control declares the option set.
  lib-expose-second-route-missing-options =
    let
      undeclared = mkTwoRoutePackage { adminOptions = false; };
      refusal =
        kixlib.expose
          {
            service = "adminService";
            route = "admin";
          }
          {
            self = { };
            config = { };
            clusterConfig = { };
            scope.fail = e: e;
            inherit lib;
          };
    in
    (
      refusal.message
      == "kix.expose: route \"admin\" reads its settings from `admin.ingress`, but the package does not declare `options.admin.ingress`."
      && refusal.fix == "Add `options.admin.ingress = kix.options.ingress;` to the package."
      && evalFails (mkExposeCluster {
        app = undeclared;
        ingress = true;
      })
      && evalFails (mkExposeCluster {
        app = undeclared;
      })
      && !(evalFails (mkExposeCluster {
        app = mkTwoRoutePackage { };
        ingress = true;
      }))
    )
    || throw "missing admin.ingress did not fail, or the control failed: ${builtins.toJSON refusal}";

  # Two routes to one Service on different ports build two controller
  # network policies with different names, through an Ingress and through
  # a Gateway.
  lib-expose-second-route-same-service =
    let
      ingressCluster = mkPolicyIngressCluster {
        app = twoPortPackage;
        appConfig.admin.ingress.host = "admin.example.test";
      };
      gatewayCluster = mkExposeCluster {
        app = twoPortPackage;
        gatewayConfig.listeners = [ httpAll ];
        build = modules: mkCluster (modules ++ [ netpolOn ]);
      };
      policies = c: namesOf (ofKind "CiliumNetworkPolicy" (manifests c));
      routes = ofKind "HTTPRoute" (manifests gatewayCluster);
      portOf = r: (builtins.head (builtins.head r.spec.rules).backendRefs).port;
      ingressPolicies = policies ingressCluster;
      gatewayPolicies = policies gatewayCluster;
    in
    (
      builtins.elem "web-from-ingress-controller" ingressPolicies
      && builtins.elem "web-from-ingress-controller-admin" ingressPolicies
      && builtins.length (ofKind "Ingress" (manifests ingressCluster)) == 2
      && builtins.elem "web-from-gateway" gatewayPolicies
      && builtins.elem "web-from-gateway-admin" gatewayPolicies
      && portOf (byName "web" routes) == 80
      && portOf (byName "web-admin" routes) == 9090
    )
    || throw "same Service on two routes: ${builtins.toJSON ingressPolicies} / ${builtins.toJSON gatewayPolicies}";

  # A named route with `paths` builds one controller network policy per
  # backend Service, and each name ends in the route id, through an Ingress
  # and through a Gateway.
  lib-expose-second-route-paths-policies =
    let
      app = mkTwoRoutePackage {
        secondExpose = kixlib.expose {
          route = "admin";
          paths = [
            {
              path = "/";
              service = "service";
            }
            {
              path = "/admin";
              service = "adminService";
            }
          ];
        };
      };
      ingressCluster = mkPolicyIngressCluster { inherit app; };
      gatewayCluster = mkExposeCluster {
        inherit app;
        gatewayConfig.listeners = [ httpAll ];
        build = modules: mkCluster (modules ++ [ netpolOn ]);
      };
      policies = c: namesOf (ofKind "CiliumNetworkPolicy" (manifests c));
      ingressPolicies = policies ingressCluster;
      gatewayPolicies = policies gatewayCluster;
    in
    (
      builtins.elem "web-from-ingress-controller" ingressPolicies
      && builtins.elem "web-from-ingress-controller-admin" ingressPolicies
      && builtins.elem "web-admin-from-ingress-controller-admin" ingressPolicies
      && !(builtins.elem "web-admin-from-ingress-controller" ingressPolicies)
      && builtins.elem "web-from-gateway" gatewayPolicies
      && builtins.elem "web-from-gateway-admin" gatewayPolicies
      && builtins.elem "web-admin-from-gateway-admin" gatewayPolicies
      && !(builtins.elem "web-admin-from-gateway" gatewayPolicies)
    )
    || throw "paths on a named route: ${builtins.toJSON ingressPolicies} / ${builtins.toJSON gatewayPolicies}";

  # A route id must start with a lowercase letter and hold only lowercase
  # letters and digits, so every name derived from it is a Nix identifier.
  # The control uses a valid id with a digit.
  lib-expose-second-route-invalid-id =
    let
      refusalFor =
        route:
        kixlib.expose
          {
            service = "adminService";
            inherit route;
          }
          {
            self = { };
            config = { };
            clusterConfig = { };
            scope.fail = e: e;
            inherit lib;
          };
      notString = refusalFor 5;
      clusterFor =
        route:
        mkExposeCluster {
          app = mkTwoRoutePackage { inherit route; };
          ingress = true;
        };
    in
    (
      evalFails (clusterFor "")
      && evalFails (clusterFor "Admin")
      && evalFails (clusterFor "a_b")
      && evalFails (clusterFor "admin-")
      && evalFails (clusterFor "a-b")
      && evalFails (clusterFor "2fa")
      && evalFails (clusterFor "studio-login")
      && !(evalFails (clusterFor "studio2"))
      &&
        notString.message
        == "kix.expose: `route` must be a string, but this call passes a value of type int."
      && notString.fix == "Set `route` to an id such as \"admin\" or \"admin2\"."
    )
    || throw "an invalid route id did not fail, or the control failed: ${builtins.toJSON notString}";

  # A derived host whose first label, `<instance>-<route>`, passes 63
  # characters fails the build. The controls use a name of exactly 63
  # characters, and the long route with its host set. The text test replaces
  # `scope.fail` with a function that returns the error as the host.
  lib-expose-second-route-long-host-label =
    let
      # "web-" and 60 characters make 64.
      longRoute = lib.concatStrings (lib.replicate 60 "a");
      fitting = lib.concatStrings (lib.replicate 59 "a");
      clusterFor =
        route: appConfig:
        mkExposeCluster {
          app = mkTwoRoutePackage { inherit route; };
          inherit appConfig;
          ingress = true;
        };
      fittingRoutes = ofKind "Ingress" (manifests (clusterFor fitting { }));
      readingFailure =
        {
          self,
          config,
          clusterConfig,
          scope,
          lib,
          ingressNginx ? null,
          ...
        }@args:
        kixlib.expose
          {
            service = "adminService";
            route = longRoute;
          }
          (
            args
            // {
              scope = args.scope // {
                fail = e: "${e.message} Fix: ${e.fix}";
              };
            }
          );
      refusal =
        (recordOf {
          cluster = mkExposeCluster {
            app = mkTwoRoutePackage {
              route = longRoute;
              secondExpose = readingFailure;
            };
            ingress = true;
          };
          part = "${longRoute}Exposure";
        }).host;
    in
    (
      refusal
      == "kix.expose: route \"${longRoute}\" has no `${longRoute}.ingress.host`, so Kix derives its host from the name \"web-${longRoute}\", which is 64 characters long. A DNS label can be at most 63 characters. Fix: Set `${longRoute}.ingress.host` on the instance to a full hostname, or shorten the instance name or the route id."
      && evalFails (clusterFor longRoute { })
      && !(evalFails (clusterFor longRoute { ${longRoute}.ingress.host = "admin.example.test"; }))
      && builtins.elem "web-${fitting}.example.test" (
        map (i: (builtins.head i.spec.rules).host) fittingRoutes
      )
    )
    || throw "an over-long derived host label did not fail, or a control failed: ${toString refusal}";

  # When no Gateway listener accepts the second route's host, the refusal
  # names `admin.ingress.host`. The test replaces `scope.fail` for that
  # call with a function that returns the error as the listener's scheme,
  # so the text can be read. The control uses a host the listener accepts.
  lib-expose-second-route-listener-refusal =
    let
      listeners = [ (httpAll // { hostname = "*.example.test"; }) ];
      readingFailure =
        {
          self,
          config,
          clusterConfig,
          scope,
          lib,
          gateway ? null,
          ...
        }@args:
        kixlib.expose
          {
            service = "adminService";
            route = "admin";
          }
          (
            args
            // {
              scope = args.scope // {
                fail = e: {
                  scheme = "${e.message} ${e.fix}";
                  port = 80;
                  warnings = [ ];
                };
              };
            }
          );
      clusterFor =
        secondExpose: host:
        mkExposeCluster {
          app = mkTwoRoutePackage { inherit secondExpose; };
          appConfig.admin.ingress.host = host;
          gatewayConfig.listeners = listeners;
        };
      refusal =
        (recordOf {
          cluster = clusterFor readingFailure "admin.other.test";
          part = "adminExposure";
        }).scheme;
    in
    (
      lib.hasInfix "accepts host \"admin.other.test\"" refusal
      && lib.hasInfix "set admin.ingress.host (or admin.ingress.extraHosts)" refusal
      && evalFails (
        clusterFor (kixlib.expose {
          service = "adminService";
          route = "admin";
        }) "admin.other.test"
      )
      && !(evalFails (
        clusterFor (kixlib.expose {
          service = "adminService";
          route = "admin";
        }) "admin.example.test"
      ))
    )
    || throw "listener refusal: ${refusal}";

  # `extraHosts` in the second option set reach only the second route.
  lib-expose-second-route-extra-hosts =
    let
      cluster = mkExposeCluster {
        app = mkTwoRoutePackage { };
        appConfig.admin.ingress = {
          host = "admin.example.test";
          extraHosts = [ "admin2.example.test" ];
        };
        gatewayConfig.listeners = [ httpAll ];
      };
      routes = ofKind "HTTPRoute" (manifests cluster);
    in
    (
      (byName "web-admin" routes).spec.hostnames == [
        "admin.example.test"
        "admin2.example.test"
      ]
      && (byName "web" routes).spec.hostnames == [ "web.example.test" ]
    )
    || throw "extraHosts: ${builtins.toJSON (map (r: r.spec.hostnames) routes)}";

  # Gateway listener matching.
  lib-expose-domain-version-listener-http =
    let
      url = urlFor { gatewayConfig.listeners = [ httpAll ]; };
    in
    url == "http://web.example.test" || throw "HTTP All: ${toString url}";

  lib-expose-domain-version-listener-prefers-https =
    let
      url = urlFor {
        gatewayConfig.listeners = [
          httpAll
          httpsAll
        ];
      };
    in
    url == "https://web.example.test" || throw "HTTP and HTTPS: ${toString url}";

  lib-expose-domain-version-listener-port =
    let
      url = urlFor { gatewayConfig.listeners = [ (httpAll // { port = 8080; }) ]; };
    in
    url == "http://web.example.test:8080" || throw "HTTP on 8080: ${toString url}";

  lib-expose-domain-version-listener-wildcard-hostname =
    let
      wildcard = [ (httpAll // { hostname = "*.example.com"; }) ];
      url = urlFor {
        gatewayConfig.listeners = wildcard;
        appConfig.ingress.host = "a.example.com";
      };
    in
    (
      url == "http://a.example.com"
      && failsWith {
        gatewayConfig.listeners = wildcard;
        appConfig.ingress.host = "example.com";
      }
    )
    || throw "wildcard hostname: ${toString url}";

  # allowedRoutes unset means Same: a route from another namespace does
  # not attach, a route from the Gateway's namespace does.
  lib-expose-domain-version-listener-same-namespace =
    let
      unset = [ (removeAttrs httpAll [ "allowedRoutes" ]) ];
      url = urlFor {
        gatewayConfig.listeners = unset;
        appNs = "gwns";
      };
    in
    (url == "http://web.example.test" && failsWith { gatewayConfig.listeners = unset; })
    || throw "allowedRoutes unset: ${toString url}";

  # Selector is not evaluated: the listener is chosen with a warning, and a
  # verified listener wins over it even when it is HTTPS.
  lib-expose-domain-version-listener-selector =
    let
      selector = {
        namespaces = {
          from = "Selector";
          selector.matchLabels.team = "web";
        };
      };
      selectorOnly = urlFor {
        gatewayConfig.listeners = [ (httpsAll // { allowedRoutes = selector; }) ];
      };
      mixed = urlFor {
        gatewayConfig.listeners = [
          (httpsAll // { allowedRoutes = selector; })
          httpAll
        ];
      };
    in
    (selectorOnly == "https://web.example.test" && mixed == "http://web.example.test")
    || throw "Selector: ${toString selectorOnly} / ${toString mixed}";

  lib-expose-domain-version-listener-imported-gateway =
    let
      r = recordOf {
        cluster = mkExposeCluster {
          app = mkWebPackage { urlField = "urlOrNull"; };
          gatewayConfig = { };
          gatewayPackage = importedGateway;
        };
      };
    in
    (
      r.via == "gateway"
      && r.host == "web.example.test"
      && r.scheme == null
      && r.urlOrNull == null
      && fails r.url
      && evalFails (mkExposeCluster {
        app = mkWebPackage { };
        gatewayConfig = { };
        gatewayPackage = importedGateway;
      })
    )
    || throw "imported gateway: ${builtins.toJSON (removeAttrs r [ "url" ])}";

  # envoy-gateway's listeners are typed: a misspelt field or a lower-case
  # protocol fails, and the defaults render the Gateway spec as before
  # (the certificate-less HTTPS placeholder is dropped).
  lib-expose-domain-version-envoy-listeners-typed =
    let
      gatewayOf =
        listeners:
        byName "gateway" (
          ofKind "Gateway" (
            manifests (mkCluster [
              gatewayApiInstance
              (controllerIn "gwns")
              {
                instances.gwns.gateway = {
                  package = envoyGatewayPackage;
                  config = lib.optionalAttrs (listeners != null) { inherit listeners; };
                };
              }
            ])
          )
        );
      defaultSpec = (normalize.normalizeManifest (gatewayOf null)).spec.listeners;
      fails = listeners: !(builtins.tryEval (builtins.deepSeq (gatewayOf listeners) true)).success;
    in
    (
      defaultSpec == [ httpAll ]
      && fails [ (httpAll // { hostName = "a.example.com"; }) ]
      && fails [ (httpAll // { protocol = "http"; }) ]
    )
    || throw "envoy-gateway listeners: ${builtins.toJSON defaultSpec}";

  # Two build entries that define the same part fail, and the fix names
  # the helpers that take part names.
  lib-expose-domain-version-build-entries-collide =
    let
      entry =
        { scope, ... }:
        {
          x = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "x";
          };
        };
      package = {
        meta.version = "test";
        build = [
          entry
          entry
          (
            { self, ... }:
            {
              root = self.x;
            }
          )
        ];
      };
      error = (import ../../eval/helpers.nix { inherit lib; }).duplicatePartsError "x";
    in
    (
      evalFails (mkCluster [ { instances.app.dup.package = package; } ])
      && lib.hasInfix "define the same part (x)" error.message
      && lib.hasInfix "If two `kix.expose` calls build these parts, set `route` on the second one" error.fix
      && lib.hasInfix "If two `kix.monitor` calls build them, set `monitorPart`, `rulesPart`, and `name` on one." error.fix
      && lib.hasInfix "use `partsOverlays` on the instance." error.fix
    )
    || throw "duplicate parts: ${builtins.toJSON error}";

  # pickRoot: one Service wins; no Service and one workload wins; anything
  # else throws.
  lib-expose-domain-version-pick-root =
    let
      svcA = mkWorkload "Service" "a";
      svcB = mkWorkload "Service" "b";
      deploy = mkWorkload "Deployment" "d";
      sts = mkWorkload "StatefulSet" "s";
      cm = mkWorkload "ConfigMap" "c";
    in
    (
      helmDag.pickRoot "rel" [
        cm
        svcA
        deploy
      ] == svcA
      &&
        helmDag.pickRoot "rel" [
          cm
          deploy
        ] == deploy
      && pickFails [
        svcA
        svcB
      ]
      && pickFails [
        deploy
        sts
      ]
      && pickFails [ cm ]
    )
    || throw "pickRoot";

  # A Service built through scope.forNamespace gets the cluster's domain.
  lib-expose-domain-version-subscope-domain =
    let
      package = {
        meta.version = "test";
        build =
          { self, scope, ... }:
          {
            cm = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "planter";
            };
            planted = (scope.forNamespace "other").mkResource {
              apiVersion = "v1";
              kind = "Service";
              name = "planted";
              spec.ports = [ { port = 80; } ];
            };
            root = {
              resource = self.cm;
              requires = [ self.planted ];
            };
          };
      };
      cluster = mkCluster [
        {
          clusterDomain = "corp.test";
          namespaces.other = { };
          instances.app.planter.package = package;
        }
      ];
      fqdn = builtins.unsafeDiscardStringContext cluster.instances.app.planter.raw.planted.out.fqdn;
    in
    lib.hasSuffix ".svc.corp.test" fqdn || throw "subscope fqdn: ${fqdn}";

  # Version grammar and ordering.
  lib-expose-domain-version-versions =
    let
      c = versions.compare;
    in
    (
      c "v1.2.3" "1.2.3" == 0
      && c "1.31" "1.31.0" == 0
      && c "1.2.3-rc.1" "1.2.3" == -1
      && c "1.2.3-alpha" "1.2.3-alpha.1" == -1
      && c "1.2.3-alpha.1" "1.2.3-beta" == -1
      && c "1.0.0-rc2" "1.0.0-rc10" == -1
      && c "1.31.2+rke2r1" "1.31.2" == 0
      && c "1.31.2-gke.1209000" "1.31.2" == 0
      && c "v1.31.2-eks-7f9249a" "1.31.2" == 0
      && c "2.10.0-cf" "2.10.0" == 0
      && c "v1.32.0-rc.1" "1.31.9" == 1
      && c "v1.32.0-rc.1" "1.32.0" == -1
      && !(versions.isVersion "external")
      && !(builtins.tryEval (versions.parse "external")).success
    )
    || throw "version ordering";

  # Constraints compare at their own precision; a less precise version is
  # unknown (null).
  lib-expose-domain-version-precision =
    (
      versions.atMost "1.30.4" "1.30" == true
      && versions.atMost "1.31.0" "1.30" == false
      && versions.atLeast "1.30.0" "1.30" == true
      && versions.atLeast "1.30.0-rc.1" "1.30" == true
      && versions.atLeast "1.31" "1.31.2" == null
      && versions.atLeast "1.31.2-rc.1" "1.31.2" == false
    )
    || throw "constraint precision";

  # meta.k8s and meta.compatibleWith: unknown warns, false fails, an
  # unparseable constraint fails, and k8sVersion is typed.
  lib-expose-domain-version-meta-checks =
    let
      k8sImprecise = diagnosticsOf {
        metaExtra.k8s.minVersion = "1.31.2";
        k8sVersion = "1.31";
      };
      k8sTooOld = diagnosticsFail {
        metaExtra.k8s.minVersion = "1.31";
        k8sVersion = "v1.30.9-gke.1";
      };
      depWord = diagnosticsOf {
        metaExtra.compatibleWith.dep.minVersion = "1.0";
        depVersion = "external";
      };
      depOk = diagnosticsOf {
        metaExtra.compatibleWith.dep.minVersion = "1.0";
        depVersion = "v1.18.4";
      };
      badConstraint = staticAssertions {
        packageMeta.compatibleWith.dep.minVersion = "abc";
        depVersion = "1.0.0";
      };
      badK8s = diagnosticsFail {
        metaExtra.k8s.minVersion = "1.30";
        k8sVersion = "latest";
      };
    in
    (
      hasWarning "less precise than minVersion" k8sImprecise
      && k8sTooOld
      && hasWarning "which is not a version number" depWord
      && depOk.failedAssertions == [ ]
      && !(builtins.any (w: lib.hasInfix "cannot check" w.message) depOk.warnings)
      && builtins.any (
        a: !a.assertion && lib.hasInfix "minVersion \"abc\" is not a version" a.message
      ) badConstraint
      && badK8s
    )
    || throw "meta checks: ${
      builtins.toJSON {
        inherit k8sImprecise depWord badConstraint;
      }
    }";

  # The rule finds cluster.local on a cluster with another domain, as whole
  # labels only (also at either end of the string), outside CRDs, and stays
  # silent on the default domain. The message quotes the first whole-label
  # hit with its surroundings.
  lib-expose-domain-version-domain-rule =
    let
      crd = configMapWith "a.b.svc.cluster.local" // {
        kind = "CustomResourceDefinition";
      };
      messageFor = v: (builtins.head (domainRule "corp.test" [ (configMapWith v) ])).message;
      quoted = v: lib.hasInfix "contains \"${v}\"" (messageFor v);
    in
    (
      builtins.length (domainRule "corp.test" [ (configMapWith "a.b.svc.cluster.local") ]) == 1
      && builtins.length (domainRule "corp.test" [ (configMapWith "cluster.local") ]) == 1
      && builtins.length (domainRule "corp.test" [ (configMapWith "cluster.local:53") ]) == 1
      && quoted "x.svc.corp.test mycluster.local a.svc.cluster.local:53"
      && quoted "cluster.local"
      && lib.hasInfix "contains \"line\\na.svc.cluster.local\\n\"" (
        messageFor "line\na.svc.cluster.local\n"
      )
      && domainRule "corp.test" [ (configMapWith "mycluster.local") ] == [ ]
      && domainRule "corp.test" [ (configMapWith "cluster.localhost") ] == [ ]
      && domainRule "corp.test" [ crd ] == [ ]
      && domainRule "east.cluster.local" [ (configMapWith "a.svc.east.cluster.local") ] == [ ]
      && domainRule "cluster.local" [ (configMapWith "a.b.svc.cluster.local") ] == [ ]
    )
    || throw "noClusterDomainLiteral";

  # An ingressNginx dependency without out.ingressClassName fails through
  # kix.fail and names the missing key.
  lib-expose-domain-version-ingress-class-missing =
    let
      args = {
        ingress = true;
        ingressPackage = classlessIngress;
      };
      ingressOf = cluster: byName "web" (ofKind "Ingress" (manifests cluster));
      rendered =
        (ingressOf (
          mkExposeCluster (
            args
            // {
              app = webWithOwnExpose;
              build = mkClusterCaught;
            }
          )
        )).spec.ingressClassName.thrown or "";
      record = builtins.head (caughtLib.records rendered);
    in
    (
      fails (manifests (mkExposeCluster args))
      && lib.hasInfix "Kix cannot build Ingress appns/web because the ingressNginx dependency does not set out.ingressClassName (the class name for spec.ingressClassName)." record.message
      && record.instance == "appns/web"
      && record.dependency == "ingressNginx"
    )
    || throw "ingress-class-missing: ${rendered}";

  # With `primary` set, one call writes an Ingress and an HTTPRoute for the
  # same hosts, a network policy for each controller, and the policy for the
  # ACME solver. The URL is the one of the primary object. Only the other
  # object tells external-dns to skip it, and every other annotation is on
  # both.
  lib-expose-both-writes-both =
    let
      check =
        primary:
        let
          cluster = mkBothCluster {
            ingress = {
              inherit primary;
              extraHosts = [ "www.example.test" ];
              annotations."external-dns.kubernetes.io/ttl" = "60";
            };
          };
          ms = manifests cluster;
          ingress = byName "web" (ofKind "Ingress" ms);
          route = byName "web" (ofKind "HTTPRoute" ms);
          policies = namesOf (ofKind "CiliumNetworkPolicy" ms);
          raw = cluster.instances.appns.web.raw;
          dnsOf = m: map (k: m.metadata.annotations.${k} or null) dnsControllerKeys;
          ttlOf = m: m.metadata.annotations."external-dns.kubernetes.io/ttl" or null;
          hosts = [
            "web.example.test"
            "www.example.test"
          ];
          skipped = [
            "none"
            "none"
          ];
          unmarked = [
            null
            null
          ];
          viaIngress = primary == "ingress";
          url = if viaIngress then "https://web.example.test" else "https://web.example.test:8443";
        in
        (
          map (r: r.host) ingress.spec.rules == hosts
          && route.spec.hostnames == hosts
          && (builtins.head ingress.spec.tls).secretName == "web-tls"
          && builtins.elem "web-from-ingress-controller" policies
          && builtins.elem "web-from-gateway" policies
          && builtins.elem "web-acme-solver-from-ingress-controller" policies
          && raw.exposure.via == primary
          && raw.exposure.url == url
          && publicUrlEnv cluster == url
          && raw.exposure.writesIngress
          && raw.exposure.writesHTTPRoute
          && raw.route.kind == (if viaIngress then "Ingress" else "HTTPRoute")
          && raw.routeSecondary.kind == (if viaIngress then "HTTPRoute" else "Ingress")
          && dnsOf ingress == (if viaIngress then unmarked else skipped)
          && dnsOf route == (if viaIngress then skipped else unmarked)
          && ttlOf ingress == "60"
          && ttlOf route == "60"
        )
        || throw "primary = ${primary}: ${
          builtins.toJSON {
            inherit policies;
            ingress = ingress.metadata;
            route = route.metadata;
            url = raw.exposure.url;
          }
        }";
    in
    check "ingress" && check "gateway";

  # The Gateway must reach the application's namespace also while the Ingress
  # is the primary way.
  lib-expose-both-needs-a-reachable-namespace =
    let
      cluster =
        backendNamespaces: primary:
        mkBothCluster {
          ingress = { inherit primary; };
          gatewayConfig = {
            listeners = [ (httpsAll // { port = 8443; }) ];
            inherit backendNamespaces;
          };
        };
      refused =
        primary: evalFails (cluster [ "other" ] primary) && !(evalFails (cluster [ "appns" ] primary));
    in
    refused "ingress" && refused "gateway";

  # The object that is not the primary waits for the primary one, whichever
  # way `primary` changes, and the primary one waits for neither. With an
  # overlay on the primary object, the other waits for the object as deployed.
  lib-expose-both-order =
    let
      hashOf = r: builtins.substring 11 32 (builtins.unsafeDiscardStringContext (toString r));
      dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";
      check =
        primary: overlay:
        let
          cluster = mkBothCluster {
            ingress = { inherit primary; };
            build =
              modules:
              mkCluster (
                modules
                ++ [
                  netpolOn
                  {
                    instances.appns.web.partsOverlays = lib.optional overlay (
                      scope: _self: super: {
                        route = scope.mkResource {
                          inherit (super.route.rawManifest) apiVersion kind spec;
                          inherit (super.route) name;
                          labels.overlaid = "yes";
                        };
                      }
                    );
                  }
                ]
              );
          };
          ms = manifests cluster;
          ofWay = way: byName "web" (ofKind (if way == "ingress" then "Ingress" else "HTTPRoute") ms);
          other = if primary == "ingress" then "gateway" else "ingress";
          inherit (cluster.instances.appns.web) raw;
        in
        (
          lib.hasInfix "requires:${hashOf raw.route}" (dependsOn (ofWay other))
          && !(lib.hasInfix (hashOf raw.routeSecondary) (dependsOn (ofWay primary)))
          && (ofWay primary).metadata.labels.overlaid or null == (if overlay then "yes" else null)
        )
        || throw "order with primary = ${primary}: ${dependsOn (ofWay other)} / ${dependsOn (ofWay primary)}";
    in
    check "ingress" false && check "gateway" false && check "ingress" true;

  # Each route has a setting of its own. The names of the second route's
  # objects and parts follow its id.
  lib-expose-both-named-route =
    let
      cluster = mkBothCluster {
        app = mkTwoRoutePackage { };
        appConfig = {
          ingress.primary = "ingress";
          admin.ingress.primary = "gateway";
        };
      };
      ms = manifests cluster;
      policies = namesOf (ofKind "CiliumNetworkPolicy" ms);
      inherit (cluster.instances.appns.web) raw;
    in
    (
      lib.sort lib.lessThan (namesOf (ofKind "Ingress" ms)) == [
        "web"
        "web-admin"
      ]
      && raw.exposure.via == "ingress"
      && raw.adminExposure.via == "gateway"
      && raw.adminRoute.kind == "HTTPRoute"
      && raw.adminRouteSecondary.kind == "Ingress"
      && builtins.elem "web-admin-from-gateway-admin" policies
      && builtins.elem "web-admin-from-ingress-controller-admin" policies
    )
    || throw "both ways on a named route: ${builtins.toJSON policies}";

  # `primary` needs both dependencies. The refusal says which one is there
  # and tells the reader to remove the setting, also on an instance that has
  # no host.
  lib-expose-both-needs-both-dependencies =
    let
      refusal =
        deps: ingress:
        refusalOf {
          inherit deps;
          ingress = {
            primary = "gateway";
          }
          // ingress;
        };
      onlyGateway = refusal (removeAttrs bothDeps [ "ingressNginx" ]) { };
      onlyIngress = refusal (removeAttrs bothDeps [ "gateway" ]) { };
      neither = refusal { } { };
      # An instance merely named `gateway` is no Gateway.
      unrelated = refusal (bothDeps // { gateway.out.url = "http://collector"; }) { };
      build =
        args:
        mkBothCluster (
          {
            ingress.primary = "ingress";
          }
          // args
        );
    in
    (
      lib.hasInfix "a `gateway` dependency and no `ingressNginx` dependency" onlyGateway.message
      && lib.hasInfix "an `ingressNginx` dependency and no `gateway` dependency" onlyIngress.message
      && lib.hasInfix "neither a `gateway` nor an `ingressNginx`" neither.message
      && unrelated.message == onlyIngress.message
      && onlyGateway.fix == "Remove `ingress.primary`."
      && onlyGateway.option == "ingress.primary"
      && evalFails (build {
        ingress = {
          primary = "ingress";
        };
        gatewayConfig = null;
      })
      && evalFails (build {
        ingress = {
          primary = "ingress";
        };
        gatewayConfig = null;
        domain = null;
      })
      && !(evalFails (build { }))
    )
    || throw "primary with one dependency: ${
      builtins.toJSON [
        onlyGateway
        onlyIngress
        neither
        unrelated
      ]
    }";

  # Without a host there is no route, so two dependencies need no choice.
  # With a host and no `primary`, the build still fails.
  lib-expose-both-no-host-needs-no-choice =
    let
      build =
        ingress:
        mkBothCluster {
          app =
            mkWebPackage {
              exposeArgs.deriveHost = false;
              urlField = "urlOrNull";
            }
            // {
              options.ingress = kixlib.options.ingress;
            };
          inherit ingress;
        };
      none = build { };
    in
    (
      (recordOf { cluster = none; }).via == null
      && ofKind "Ingress" (manifests none) == [ ]
      && ofKind "HTTPRoute" (manifests none) == [ ]
      && evalFails (build {
        host = "web.example.test";
      })
      && !(evalFails (build {
        host = "web.example.test";
        primary = "ingress";
      }))
    )
    || throw "both dependencies and no host: ${
      builtins.toJSON (removeAttrs (recordOf { cluster = none; }) [ "url" ])
    }";

  # While `primary` is set, the `controller` annotation of external-dns
  # belongs to Kix, under both prefixes, in the instance's annotations and in
  # the package's defaults. Without `primary` it stays free.
  lib-expose-both-refuses-dns-controller =
    let
      refusal =
        key: from:
        refusalOf {
          deps = bothDeps;
          ingress = {
            primary = "ingress";
          }
          // lib.optionalAttrs (from == "instance") { annotations.${key} = "dns-controller"; };
          exposeArgs = lib.optionalAttrs (from == "package") {
            defaultAnnotations.${key} = "dns-controller";
          };
        };
      refusals = lib.concatMap (key: [
        {
          inherit key;
          r = refusal key "instance";
          text = "`ingress.annotations` sets the annotation `${key}`";
        }
        {
          inherit key;
          r = refusal key "package";
          text = "This package sets the annotation `${key}`";
        }
      ]) dnsControllerKeys;
      annotated = primary: {
        annotations.${builtins.head dnsControllerKeys} = "other";
        inherit primary;
      };
    in
    (
      lib.all (x: lib.hasPrefix x.text (x.r.message or "") && lib.hasInfix x.key x.r.fix) refusals
      && evalFails (mkBothCluster {
        ingress = annotated "ingress";
      })
      && !(evalFails (mkBothCluster {
        ingress = annotated null;
        gatewayConfig = null;
      }))
    )
    || throw "external-dns controller annotation: ${
      builtins.toJSON (map (x: x.r.message or null) refusals)
    }";

  # A Gateway ignores the ingress-nginx annotations that limit access. Each
  # one gives a warning wherever `kix.expose` writes an HTTPRoute, whether the
  # instance or the package sets it. An Ingress alone gives none, and neither
  # does an annotation that limits nothing.
  lib-expose-access-limit-warning =
    let
      rule = "library.accessLimitIngressOnly";
      nginx = k: "nginx.ingress.kubernetes.io/${k}";
      accessKeys = map nginx [
        "auth-url"
        "auth-type"
        "auth-tls-secret"
        "whitelist-source-range"
        "allowlist-source-range"
        "denylist-source-range"
      ];
      harmless.${nginx "proxy-body-size"} = "64m";
      warningsIn =
        cluster:
        builtins.filter (w: (w.rule or null) == rule) cluster.instances.appns.web._diagnostics.warnings;
      warningsOf = args: warningsIn (mkBothCluster args);
      withKeys =
        primary: keys:
        warningsOf {
          ingress = {
            inherit primary;
            annotations = harmless // lib.genAttrs keys (_: "x");
          };
        };
      # One warning, on the HTTPRoute, that names exactly `keys`.
      names =
        keys: ws:
        builtins.length ws == 1
        && lib.hasPrefix "HTTPRoute appns/web: " (builtins.head ws).message
        && lib.all (k: lib.hasInfix "`${k}`" (builtins.head ws).message == builtins.elem k keys) (
          accessKeys ++ builtins.attrNames harmless
        );
      gatewayOnly =
        annotations:
        warningsIn (mkPolicyIngressCluster {
          app = mkMovingApp { };
          appConfig.ingress = { inherit annotations; };
          gatewayConfig.listeners = [ httpsAll ];
          ingress = false;
          issuer = false;
        });
      ingressOnly = warningsOf {
        ingress.annotations = lib.genAttrs accessKeys (_: "x");
        gatewayConfig = null;
      };
      fromPackage = warningsOf {
        ingress.primary = "ingress";
        exposeArgs.defaultAnnotations.${builtins.head accessKeys} = "x";
      };
      urlOnGateway = gatewayOnly { ${nginx "auth-url"} = "x"; };
      fixHas = text: ws: lib.hasInfix text (builtins.head ws).fix;
      results = {
        # During a move the fix prints an exception for this HTTPRoute alone.
        # With no Ingress left, it says where to remove the annotation.
        fixDuringMove =
          fixHas "namespace = \"appns\"; object = \"HTTPRoute/web\"; accept = true;" fromPackage
          &&
            (builtins.head fromPackage).object == {
              kind = "HTTPRoute";
              name = "web";
            }
          && !(fixHas "remove the" fromPackage);
        fixGatewayOnly =
          fixHas "remove the ingress-nginx annotations from `config.ingress.annotations`." urlOnGateway
          && !(fixHas "scorecard.exceptions" urlOnGateway);
        clientCertificates =
          let
            certificateOnly = withKeys "ingress" [ (nginx "auth-tls-secret") ];
            both = withKeys "ingress" accessKeys;
          in
          fixHas "no HTTP listener serves this host" certificateOnly
          && !(fixHas "SecurityPolicy" certificateOnly)
          && fixHas "no HTTP listener serves this host" both
          && fixHas "SecurityPolicy" both
          && fixHas "SecurityPolicy" fromPackage
          && !(fixHas "ClientTrafficPolicy" fromPackage);
        eachKey = lib.all (k: names [ k ] (withKeys "ingress" [ k ])) accessKeys;
        bothPrimaries = lib.all (primary: names accessKeys (withKeys primary accessKeys)) [
          "ingress"
          "gateway"
        ];
        gatewayOnly = names [ (nginx "auth-url") ] urlOnGateway;
        fromPackage = names [ (builtins.head accessKeys) ] fromPackage;
        ingressOnly = ingressOnly == [ ];
        harmless = withKeys "ingress" [ ] == [ ] && gatewayOnly harmless == [ ];
      };
    in
    lib.all lib.id (builtins.attrValues results)
    || throw "access limit warning: ${builtins.toJSON results}";

  # A listener must accept the hosts also while the Ingress is the primary
  # object. The control uses a listener for the host.
  lib-expose-both-checks-listener =
    let
      build =
        hostname:
        mkBothCluster {
          ingress.primary = "ingress";
          gatewayConfig.listeners = [ (httpAll // { inherit hostname; }) ];
        };
    in
    evalFails (build "*.other.test") && !(evalFails (build "*.example.test"));

  # What an Ingress cannot do is still refused while an Ingress is written,
  # whichever object is the primary one. The refusal says that such a route
  # cannot run both ways. The control has only the Gateway.
  lib-expose-both-refuses-gateway-only-routes =
    let
      cases = [
        {
          filters = [
            {
              type = "ResponseHeaderModifier";
              responseHeaderModifier.remove = [ "Server" ];
            }
          ];
        }
        {
          extraRules = [
            {
              matches = [
                {
                  path = {
                    type = "Exact";
                    value = "/metrics";
                  };
                }
              ];
            }
          ];
        }
        {
          service = null;
          paths = [
            {
              path = "/";
              service = "service";
              methods = [ "GET" ];
            }
          ];
        }
      ];
      refusal =
        primary: exposeArgs:
        refusalOf {
          deps = bothDeps;
          ingress = { inherit primary; };
          inherit exposeArgs;
        };
      wrong = lib.concatMap (
        exposeArgs:
        builtins.filter
          (
            primary:
            !(
              lib.hasInfix "cannot use an Ingress and an HTTPRoute at the same time"
                (refusal primary exposeArgs).fix or ""
              && evalFails (mkBothCluster {
                ingress = { inherit primary; };
                inherit exposeArgs;
              })
              && !(evalFails (mkExposeCluster {
                app = mkMovingApp exposeArgs;
                gatewayConfig.listeners = [ httpAll ];
              }))
            )
          )
          [
            "ingress"
            "gateway"
          ]
      ) cases;
    in
    wrong == [ ] || throw "gateway-only routes written both ways: ${builtins.toJSON wrong}";
}
