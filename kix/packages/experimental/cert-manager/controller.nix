# cert-manager controller: reconciles Certificates, Issuers, ACME Orders, and
# Challenges, and creates Certificates for annotated Ingresses and Gateways
# (ingress-shim).

{
  self,
  config,
  scope,
  lib,
  kix,
  availability,
  prometheus ? null,
  controllerIdentity ? null,
  ...
}:
let
  common = import ./common.nix { inherit lib; };
  credentials = common.controllerCredentials { inherit kix scope controllerIdentity; };
  labels = (common.labels name).controller;
  name = scope.instanceName;
  ns = scope.namespaceName;
  metricsOn = config.metrics.enabled && prometheus != null;
  acmesolverImage = kix.image.ref config.operandImages.acmesolver;

  inherit (scope.rbac)
    group
    core
    grant
    watch
    reconcile
    finalize
    own
    readWrite
    full
    emit
    watchAndFinalize
    allow
    restrictTo
    mkClusterRoleSet
    mkRoleSet
    ;

  cm = group "cert-manager.io" [
    "issuers"
    "clusterissuers"
    "certificates"
    "certificaterequests"
    "signers"
  ];
  acme = group "acme.cert-manager.io" [
    "orders"
    "challenges"
  ];
  gw = group "gateway.networking.k8s.io" [
    "gateways"
    "httproutes"
    "listenersets"
  ];
  net = group "networking.k8s.io" [ "ingresses" ];
  certs = group "certificates.k8s.io" [
    "certificatesigningrequests"
    "signers"
  ];
  authz = group "authorization.k8s.io" [ "subjectaccessreviews" ];
  coord = group "coordination.k8s.io" [ "leases" ];
  ocp = group "route.openshift.io" [ ];

  mkControllerSubject = sa: [
    {
      kind = "ServiceAccount";
      name = sa.out.name;
      namespace = ns;
    }
  ];

  controllerClusterRoles = mkClusterRoleSet scope {
    subjects = mkControllerSubject self.controllerServiceAccount;
    inherit labels;
    roles = {

      "${name}-controller-issuers" = grant [
        (cm.issuers |> reconcile)
        (core.secrets |> readWrite)
        (core.events |> emit)
      ];

      "${name}-controller-clusterissuers" = grant [
        (cm.clusterissuers |> reconcile)
        (core.secrets |> readWrite)
        (core.events |> emit)
      ];

      "${name}-controller-certificates" = grant [
        (cm.certificates |> reconcile)
        (cm.certificaterequests |> reconcile)
        (cm.certificates |> finalize)
        (cm.certificaterequests |> finalize)
        (cm.clusterissuers |> watch)
        (cm.issuers |> watch)
        (acme.orders |> own)
        (core.secrets |> full)
        (core.events |> emit)
      ];

      "${name}-controller-orders" = grant [
        (
          [
            acme.orders
            acme.challenges
          ]
          |> watch
        )
        (
          acme.orders
          |> allow [
            "update"
            "patch"
          ]
        )
        (
          (acme "orders/status")
          |> allow [
            "update"
            "patch"
          ]
        )
        (
          acme.challenges
          |> allow [
            "create"
            "delete"
          ]
        )
        (acme.orders |> finalize)
        (cm.clusterissuers |> finalize)
        (cm.issuers |> finalize)
        (cm.clusterissuers |> watch)
        (cm.issuers |> watch)
        (core.secrets |> watch)
        (core.events |> emit)
      ];

      "${name}-controller-challenges" = grant [
        (acme.challenges |> reconcile)
        (acme.challenges |> finalize)
        (cm.issuers |> watch)
        (cm.clusterissuers |> watch)
        (core.secrets |> watch)
        (core.events |> emit)
        (core.pods |> own)
        (core.services |> own)
        (net.ingresses |> readWrite)
        (gw.httproutes |> readWrite)
        (ocp "routes/custom-host" |> allow [ "create" ])
      ];

      "${name}-controller-ingress-shim" = grant [
        (
          cm.certificates
          |> allow [
            "create"
            "update"
            "delete"
          ]
        )
        (
          cm.certificaterequests
          |> allow [
            "create"
            "update"
            "delete"
          ]
        )
        (cm.certificates |> watch)
        (cm.certificaterequests |> watch)
        (cm.issuers |> watch)
        (cm.clusterissuers |> watch)
        (net.ingresses |> watchAndFinalize)
        (gw.gateways |> watchAndFinalize)
        (gw.httproutes |> watchAndFinalize)
        (gw.listenersets |> watchAndFinalize)
        (core.events |> emit)
      ];

      "${name}-controller-approve:cert-manager-io" = grant [
        (
          cm.signers
          |> restrictTo [
            "issuers.cert-manager.io/*"
            "clusterissuers.cert-manager.io/*"
          ]
          |> allow [ "approve" ]
        )
      ];

      "${name}-controller-certificatesigningrequests" = grant [
        (
          certs.certificatesigningrequests
          |> allow [
            "get"
            "list"
            "watch"
            "update"
          ]
        )
        (
          certs "certificatesigningrequests/status"
          |> allow [
            "update"
            "patch"
          ]
        )
        (
          certs.signers
          |> restrictTo [
            "issuers.cert-manager.io/*"
            "clusterissuers.cert-manager.io/*"
          ]
          |> allow [ "sign" ]
        )
        (authz.subjectaccessreviews |> allow [ "create" ])
      ];
    };
  };

  controllerLeaderElection = mkRoleSet scope {
    subjects = mkControllerSubject self.controllerServiceAccount;
    inherit labels;
    roles = {
      "${name}:leaderelection" = grant [
        (
          coord.leases
          |> restrictTo [ "cert-manager-controller" ]
          |> allow [
            "get"
            "update"
            "patch"
          ]
        )
        (coord.leases |> allow [ "create" ])
      ];
    };
  };

in
{
  # With a cloud identity, the controller calls the DNS APIs of keyless
  # Route 53, Cloud DNS, and Azure DNS solvers with it.
  controllerServiceAccount =
    {
      apiVersion = "v1";
      kind = "ServiceAccount";
      inherit name labels;
      extra.automountServiceAccountToken = true;
    }
    |> credentials.bind
    |> scope.mkResource;

  # Aggregated into the built-in view, edit, admin, and cluster-reader roles
  # by label; nothing binds them directly.
  clusterViewRole = scope.mkClusterResource {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "ClusterRole";
    name = "${name}-cluster-view";
    labels = labels // {
      "rbac.authorization.k8s.io/aggregate-to-cluster-reader" = "true";
    };
    extra.rules = grant [ (cm.clusterissuers |> watch) ];
  };

  viewRole = scope.mkClusterResource {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "ClusterRole";
    name = "${name}-view";
    labels = labels // {
      "rbac.authorization.k8s.io/aggregate-to-view" = "true";
      "rbac.authorization.k8s.io/aggregate-to-edit" = "true";
      "rbac.authorization.k8s.io/aggregate-to-admin" = "true";
      "rbac.authorization.k8s.io/aggregate-to-cluster-reader" = "true";
    };
    extra.rules = grant [
      (cm.certificates |> watch)
      (cm.certificaterequests |> watch)
      (cm.issuers |> watch)
      (acme.challenges |> watch)
      (acme.orders |> watch)
    ];
  };

  editRole =
    let
      edit = allow [
        "create"
        "delete"
        "deletecollection"
        "patch"
        "update"
      ];
    in
    scope.mkClusterResource {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      name = "${name}-edit";
      labels = labels // {
        "rbac.authorization.k8s.io/aggregate-to-edit" = "true";
        "rbac.authorization.k8s.io/aggregate-to-admin" = "true";
      };
      extra.rules = grant [
        (cm.certificates |> edit)
        (cm.certificaterequests |> edit)
        (cm.issuers |> edit)
        (cm "certificates/status" |> allow [ "update" ])
        # The controller creates Challenges and Orders; users may only
        # clean them up or edit a Challenge.
        (
          acme.challenges
          |> allow [
            "delete"
            "deletecollection"
            "patch"
            "update"
          ]
        )
        (
          acme.orders
          |> allow [
            "delete"
            "deletecollection"
          ]
        )
      ];
    };

  # Exists only for scraping.
  controllerService =
    if metricsOn then
      scope.mkResource {
        apiVersion = "v1";
        kind = "Service";
        inherit name;
        inherit labels;
        spec = {
          type = "ClusterIP";
          selector = self.controllerDeployment.out.selector;
          ports = [
            {
              name = "http-metrics";
              port = common.ports.metrics;
              protocol = "TCP";
              targetPort = common.ports.metrics;
            }
          ];
        };
      }
    else
      null;

  controllerDeployment =
    {
      inherit name labels;
      # The controller watches every cert-manager kind and crashes until the
      # API server serves them.
      requires = builtins.attrValues self.crds;
      # The container has a liveness probe, so this entry covers the missing
      # readiness probe only.
      accept = [
        {
          rule = "reliability.hasReadinessProbe";
          container = "cert-manager-controller";
          reason = "The cert-manager v1.21.3 controller serves /livez on its health port and has no readiness endpoint.";
        }
      ];
      spec = {
        # Leader-elected: one replica serves; from `node` up a standby takes
        # over when a node is lost.
        replicas = kix.availability.pick availability {
          none = 1;
          pod = 1;
          node = 2;
          zone = 2;
        };
        selector.matchLabels = labels;
        template.spec = {
          serviceAccount = self.controllerServiceAccount;
          # Kubernetes' default, set because the scorecard asks every
          # workload to set it.
          terminationGracePeriodSeconds = 30;
          enableServiceLinks = false;
          securityContext = common.podSecurityContext;
          containers = [
            {
              name = "cert-manager-controller";
              image = kix.image.ref config.image;
              imagePullPolicy = config.image.pullPolicy;
              # The controller parses flags with cobra and pflag
              # (cmd/controller/app/start.go upstream).
              args = kix.mergeArgs {
                inherit scope;
                parser = "gnu";
                args = [
                  "--v=2"
                  {
                    flags = [ "--cluster-resource-namespace=$(POD_NAMESPACE)" ];
                    reason = "ClusterIssuer Secrets are created in namespace \"${ns}\", so the controller must read them from there.";
                  }
                  {
                    flags = [ "--leader-election-namespace=${ns}" ];
                    reason = "the leader-election Role grants access only in namespace \"${ns}\".";
                  }
                  {
                    flags = [ "--acme-http01-solver-image=${acmesolverImage}" ];
                    from = "the operandImages.acmesolver option";
                    fix = "Remove it from extraArgs and set operandImages.acmesolver instead.";
                  }
                ];
              } config.extraArgs;
              ports = [
                {
                  name = "http-metrics";
                  containerPort = common.ports.metrics;
                  protocol = "TCP";
                }
                {
                  name = "http-healthz";
                  containerPort = common.ports.controllerHealthz;
                  protocol = "TCP";
                }
              ];
              securityContext = common.containerSecurityContext;
              # --cluster-resource-namespace expands $(POD_NAMESPACE), and
              # Kubernetes leaves an undefined variable unexpanded.
              env = kix.mkEnvVars (
                kix.mergeEnv {
                  inherit scope;
                  owned = [
                    {
                      vars.POD_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace";
                      from = "the pod's namespace";
                      fix = "Remove it; --cluster-resource-namespace reads it.";
                    }
                  ];
                } config.env
              );
              livenessProbe = {
                httpGet = {
                  port = "http-healthz";
                  path = "/livez";
                  scheme = "HTTP";
                };
                initialDelaySeconds = 10;
                periodSeconds = 10;
                timeoutSeconds = 15;
                successThreshold = 1;
                failureThreshold = 8;
              };
              inherit (config) resources;
            }
          ];
          nodeSelector."kubernetes.io/os" = "linux";
        };
      };
    }
    |> scope.mkDeployment;
}
// controllerClusterRoles
// controllerLeaderElection
