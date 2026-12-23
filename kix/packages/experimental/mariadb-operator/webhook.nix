# The admission webhook of mariadb-operator, the cert-controller that issues
# its certificate, and the Job that checks the webhook answers.

{
  group,
  metricsPort,
  webhookPort,
  webhookServiceName,
  certControllerMetricsServiceName,
  labelsFor,
  podSecurityContext,
  containerSecurityContext,
  subjectsFor,
  metricsServiceFor,
  hasMetrics,
}:

{
  self,
  config,
  clusterConfig,
  scope,
  kix,
  availability,
  lib,
  prometheus ? null,
  ...
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  healthPort = 8081;
  caDir = "/tmp/k8s-webhook-server/certificate-authority";
  certDir = "/tmp/k8s-webhook-server/serving-certs";
  certControllerName = "${name}-cert-controller";
  caSecretName = "${name}-webhook-ca";
  certSecretName = "${name}-webhook-cert";
  # The leader election ID compiled into cmd/controller/cert_controller.go.
  certControllerLeaseName = "cert-controller.mariadb-operator.mariadb.com";

  webhookLabels = labelsFor "webhook";
  certControllerLabels = labelsFor "cert-controller";

  # The kinds the webhook validates, by plural.
  validated = {
    backups = "backup";
    connections = "connection";
    databases = "database";
    grants = "grant";
    mariadbs = "mariadb";
    maxscales = "maxscale";
    physicalbackups = "physicalbackup";
    pointintimerecoveries = "pointintimerecovery";
    restores = "restore";
    sqljobs = "sqljob";
    users = "user";
  };

  inherit (scope.rbac)
    allow
    core
    emit
    grant
    mkClusterRoleSet
    mkRoleSet
    restrictTo
    watch
    ;
  rbacGroup = scope.rbac.group;
  admission = rbacGroup "admissionregistration.k8s.io" [
    "mutatingwebhookconfigurations"
    "validatingwebhookconfigurations"
  ];
  coordination = rbacGroup "coordination.k8s.io" [ "leases" ];
  discovery = rbacGroup "discovery.k8s.io" [ "endpointslices" ];
  events = rbacGroup "events.k8s.io" [ "events" ];

  serviceAccount =
    accountName:
    scope.mkResource {
      apiVersion = "v1";
      kind = "ServiceAccount";
      name = accountName;
    };

  readyz = {
    httpGet = {
      path = "/readyz";
      port = "health";
    };
    periodSeconds = 5;
  };

  # The metrics server answers on every replica. No component registers a
  # liveness check.
  metricsProbe = {
    httpGet = {
      path = "/metrics";
      port = "metrics";
    };
    timeoutSeconds = 5;
  };

  checkName = "${name}-webhook-check";
  checkLabels = labelsFor "webhook-check";
  checkFile = "mariadb.json";
  checkMariadb = builtins.toJSON {
    apiVersion = "${group}/v1alpha1";
    kind = "MariaDB";
    # A fixed name fails the dry-run when a MariaDB of that name exists.
    metadata = {
      generateName = "${checkName}-";
      namespace = ns;
    };
    spec = {
      rootEmptyPassword = true;
      storage.size = "1Gi";
    };
  };
in
{
  webhookServiceAccount = serviceAccount webhookServiceName;
  certControllerServiceAccount = serviceAccount certControllerName;

  # From templates/cert-controller/rbac.yaml in the chart, narrowed. The
  # cert-controller reads through a cache that covers every namespace, so it
  # needs list and watch on every Secret, and it watches both kinds of webhook
  # configuration. It patches only the one the package renders.
  certControllerClusterRole = mkClusterRoleSet scope {
    subjects = subjectsFor self.certControllerServiceAccount;
    roles.${certControllerName} = grant [
      (admission.mutatingwebhookconfigurations |> watch)
      (admission.validatingwebhookconfigurations |> watch)
      (
        admission.validatingwebhookconfigurations |> restrictTo [ webhookServiceName ] |> allow [ "patch" ]
      )
      (core.secrets |> watch)
      (discovery.endpointslices |> watch)
      # Events about the cluster-scoped configuration go to the default
      # namespace.
      (events.events |> emit)
    ];
  };

  certControllerRole = mkRoleSet scope {
    subjects = subjectsFor self.certControllerServiceAccount;
    roles.${certControllerName} = grant [
      # Create cannot be limited by name.
      (core.secrets |> allow [ "create" ])
      (
        core.secrets
        |> restrictTo [
          caSecretName
          certSecretName
        ]
        |> allow [ "patch" ]
      )
      (coordination.leases |> allow [ "create" ])
      (
        coordination.leases
        |> restrictTo [ certControllerLeaseName ]
        |> allow [
          "get"
          "update"
          "patch"
        ]
      )
    ];
  };

  # The cert-controller writes its CA only into configurations with this
  # annotation (internal/controller/webhookconfig_controller.go upstream).
  validatingWebhook = scope.mkClusterResource {
    apiVersion = "admissionregistration.k8s.io/v1";
    kind = "ValidatingWebhookConfiguration";
    name = webhookServiceName;
    annotations."k8s.mariadb.com/webhook" = "";
    extra.webhooks = lib.mapAttrsToList (plural: singular: {
      name = "v${singular}-v1alpha1.kb.io";
      admissionReviewVersions = [ "v1" ];
      clientConfig.service = {
        name = webhookServiceName;
        namespace = ns;
        path = "/validate-k8s-mariadb-com-v1alpha1-${singular}";
        port = 443;
      };
      failurePolicy = "Fail";
      rules = [
        {
          apiGroups = [ group ];
          apiVersions = [ "v1alpha1" ];
          operations = [
            "CREATE"
            "UPDATE"
          ];
          resources = [ plural ];
        }
      ];
      sideEffects = "None";
    }) validated;
  };

  # The cert-controller creates the two Secrets and becomes ready only after
  # the webhook answers, so the Deployment cannot wait for it. The volumes are
  # optional: a pod starts without the files, waits up to three minutes for
  # them (waitForCerts in cmd/controller/webhook.go upstream), and the kubelet
  # writes them within its sync period of about a minute.
  webhookDeployment = scope.mkDeployment {
    name = webhookServiceName;
    spec = {
      replicas = kix.availability.pick availability {
        none = 1;
        pod = 2;
        node = 2;
        zone = 2;
      };
      selector.matchLabels = webhookLabels;
      template.spec = {
        serviceAccount = self.webhookServiceAccount;
        # The process exits at once when it finds no client configuration, and
        # makes no API request afterwards.
        automountServiceAccountToken = true;
        securityContext = podSecurityContext;
        terminationGracePeriodSeconds = 30;
        containers = [
          {
            name = "webhook";
            image = kix.image.ref config.image;
            imagePullPolicy = config.image.pullPolicy;
            args = [
              "webhook"
              "--ca-cert-path=${caDir}/tls.crt"
              "--cert-dir=${certDir}"
              "--dns-name=${webhookServiceName}.$(POD_NAMESPACE).svc"
              "--port=${toString webhookPort}"
              "--metrics-addr=:${toString metricsPort}"
              "--health-addr=:${toString healthPort}"
              "--log-level=info"
            ];
            env = kix.mkEnvVars { POD_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace"; };
            ports = [
              (kix.port "webhook" webhookPort)
              (kix.port "metrics" metricsPort)
              (kix.port "health" healthPort)
            ];
            # The process serves nothing until it has a certificate, and exits
            # by itself after three minutes without one, so the startup probe
            # allows a little longer.
            startupProbe = metricsProbe // {
              periodSeconds = 5;
              failureThreshold = 40;
            };
            livenessProbe = metricsProbe // {
              periodSeconds = 20;
            };
            # Ready while the certificate is valid for the Service's name. A
            # restart renews no certificate, so liveness does not read it.
            readinessProbe = readyz;
            # A terminating pod keeps serving until the API server stops
            # sending it admission requests, which would otherwise fail.
            lifecycle.preStop.sleep.seconds = 10;
            resources = config.webhook.resources;
            securityContext = containerSecurityContext;
            volumeMounts = [
              {
                name = "ca";
                mountPath = caDir;
                readOnly = true;
              }
              {
                name = "cert";
                mountPath = certDir;
                readOnly = true;
              }
            ];
          }
        ];
        volumes = [
          {
            name = "ca";
            secret = {
              secretName = kix.untrackedRef {
                name = caSecretName;
                by = "self";
              };
              optional = true;
              # The Secret also holds the CA's private key.
              items = [
                {
                  key = "tls.crt";
                  path = "tls.crt";
                }
              ];
            };
          }
          {
            name = "cert";
            secret = {
              secretName = kix.untrackedRef {
                name = certSecretName;
                by = "self";
              };
              optional = true;
            };
          }
        ];
      };
    };
  };

  # An intent in `meta` would open the port on every pod of the package. Null
  # when the cluster has no network policy enforcer.
  webhookIngressPolicy = kix.operandPolicy {
    inherit scope;
    name = "${webhookServiceName}-apiserver-ingress";
    operandOf = null;
    selector = webhookLabels;
    ingress =
      (scope.networkPolicyEnforcer.netpol.translateIntentRules {
        intents.webhook.ingress = [
          {
            from = "apiserver";
            ports = [
              {
                port = webhookPort;
                protocol = "TCP";
              }
            ];
          }
        ];
      }).ingressRules;
  };

  # Also the webhook's metrics Service, so no second Service selects its pods.
  webhookService = scope.mkResource {
    apiVersion = "v1";
    kind = "Service";
    name = webhookServiceName;
    labels = webhookLabels;
    spec = {
      selector = self.webhookDeployment.out.selector;
      ports = [
        {
          name = "webhook";
          port = 443;
          targetPort = webhookPort;
          protocol = "TCP";
        }
      ]
      ++ lib.optional (hasMetrics config prometheus) {
        name = "metrics";
        port = metricsPort;
        targetPort = metricsPort;
        protocol = "TCP";
      };
    };
  };

  # Its readiness waits for the webhook's endpoints, so it does not require
  # the webhook Deployment, whose pods wait for the certificate it issues.
  certControllerDeployment = scope.mkDeployment {
    name = certControllerName;
    requires = [
      self.validatingWebhook
    ]
    ++ builtins.attrValues self.certControllerClusterRole
    ++ builtins.attrValues self.certControllerRole;
    spec = {
      replicas = kix.availability.pick availability {
        none = 1;
        pod = 1;
        node = 2;
        zone = 2;
      };
      selector.matchLabels = certControllerLabels;
      template.spec = {
        serviceAccount = self.certControllerServiceAccount;
        securityContext = podSecurityContext;
        terminationGracePeriodSeconds = 30;
        containers = [
          {
            name = "cert-controller";
            image = kix.image.ref config.image;
            imagePullPolicy = config.image.pullPolicy;
            # The lifetimes are the chart's: a CA for three years and a
            # certificate for 90 days, each renewed with a third left.
            args = [
              "cert-controller"
              "--ca-secret-name=${caSecretName}"
              "--ca-secret-namespace=${ns}"
              "--ca-lifetime=26280h"
              "--cert-secret-name=${certSecretName}"
              "--cert-secret-namespace=${ns}"
              "--cert-lifetime=2160h"
              "--renew-before-percentage=33"
              "--service-name=${webhookServiceName}"
              "--service-namespace=${ns}"
              "--requeue-duration=5m"
              "--metrics-addr=:${toString metricsPort}"
              "--health-addr=:${toString healthPort}"
              "--log-level=info"
              "--leader-elect"
            ];
            env = kix.mkEnvVars { CLUSTER_NAME = clusterConfig.clusterDomain; };
            ports = [
              (kix.port "metrics" metricsPort)
              (kix.port "health" healthPort)
            ];
            startupProbe = metricsProbe // {
              periodSeconds = 5;
              failureThreshold = 24;
            };
            livenessProbe = metricsProbe // {
              periodSeconds = 20;
            };
            # Ready once it has written the CA and the webhook has a ready
            # endpoint.
            readinessProbe = readyz;
            resources = config.certController.resources;
            securityContext = containerSecurityContext;
          }
        ];
      };
    };
  };

  certControllerMetricsService =
    if hasMetrics config prometheus then
      metricsServiceFor certControllerMetricsServiceName self.certControllerDeployment
        certControllerLabels
    else
      null;

  webhookCheckServiceAccount = scope.mkResource {
    apiVersion = "v1";
    kind = "ServiceAccount";
    name = checkName;
    labels = checkLabels;
    extra.automountServiceAccountToken = true;
  };

  # A dry-run create needs the create verb; the API server persists nothing.
  webhookCheckRole = mkRoleSet scope {
    subjects = subjectsFor self.webhookCheckServiceAccount;
    labels = checkLabels;
    roles.${checkName} = grant [ (allow [ "create" ] (rbacGroup group [ "mariadbs" ]).mariadbs) ];
  };

  webhookCheckManifest = scope.mkResource {
    apiVersion = "v1";
    kind = "ConfigMap";
    name = checkName;
    labels = checkLabels;
    data.${checkFile} = checkMariadb;
  };

  webhookCheck =
    {
      name = checkName;
      labels = checkLabels;
      # The dry run also passes through the policy that reads volume claims. An
      # API server that has not loaded the claims yet refuses every create, so
      # the check holds back the first MariaDB until it has.
      requires = [ self.existingDataPolicyBinding ] ++ builtins.attrValues self.webhookCheckRole;
      spec = {
        # The kubelet restarts the container with a growing delay (10 s
        # doubling to 5 min), so eight attempts span about 15 minutes.
        backoffLimit = 8;
        template = {
          metadata = {
            labels = checkLabels;
            # A Job's pod template is immutable, so the deploy replaces the
            # Job when its content changes. These put the content of the
            # webhook and of what serves it into that content, so the check
            # runs again when any of them changes.
            annotations = {
              "checksum/webhook-deployment" = self.webhookDeployment.out.contentHash;
              "checksum/webhook-service" = self.webhookService.out.contentHash;
              "checksum/cert-controller" = self.certControllerDeployment.out.contentHash;
              "checksum/validating-webhook" = self.validatingWebhook.out.contentHash;
              "checksum/crd" = self.crds.mariadbs.out.contentHash;
              "checksum/existing-data-policy" = self.existingDataPolicy.out.contentHash;
            };
          };
          spec = {
            restartPolicy = "OnFailure";
            serviceAccount = self.webhookCheckServiceAccount;
            enableServiceLinks = false;
            # The kubectl image declares user 0.
            securityContext = podSecurityContext;
            containers = [
              {
                name = "webhook-check";
                image = kix.image.ref config.webhookCheck.image;
                imagePullPolicy = config.webhookCheck.image.pullPolicy;
                args = [
                  "create"
                  "--dry-run=server"
                  "--output=name"
                  "--filename=/check/${checkFile}"
                ];
                # kubectl writes its discovery cache under $HOME.
                env = kix.mkEnvVars { HOME = "/tmp"; };
                securityContext = containerSecurityContext;
                # A ResourceQuota on requests or limits refuses a pod that
                # does not set them, and every MariaDB waits on this Job.
                resources = {
                  requests = {
                    cpu = "10m";
                    memory = "32Mi";
                  };
                  limits = {
                    cpu = "200m";
                    memory = "128Mi";
                  };
                };
              }
            ];
          };
        };
      };
    }
    |> kix.withMounts [
      (kix.mount.configMap self.webhookCheckManifest {
        mountPath = "/check";
        readOnly = true;
      })
      (kix.mount.emptyDir {
        name = "tmp";
        mountPath = "/tmp";
      })
    ]
    |> scope.mkJob;
}
