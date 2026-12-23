# aws-load-balancer-controller: creates AWS load balancers for Services,
# Ingresses, and Gateways of an EKS cluster.
#
# Renders the controller Deployment with its roles (rbac/), the
# CustomResourceDefinitions (crds/), both vendored from the release, its
# admission webhooks with a certificate from cert-manager, an IngressClass
# with its IngressClassParams, and, with the gatewayApi dependency, two
# GatewayClasses.
#
# Dependencies:
#   controllerIdentity     the IAM role the controller acts as
#                          (`kix.cloudIdentity.aws { roleArn = "..."; }`).
#   certManager            issues the webhook certificate. cert-manager keeps
#                          it in a Secret and renews it, so a deploy does not
#                          change it.
#   gatewayApi (optional)  the Gateway API CRDs (1.6 or later). With it, the
#                          controller serves Gateways.
#   prometheus (optional)  a metrics Service, a ServiceMonitor, and alerts
#                          while `metrics.enabled`.
#
# Minimal instance:
#
#   instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
#   instances.kube-system.aws-load-balancer-controller = {
#     package = packages.experimental.aws-load-balancer-controller;
#     deps.controllerIdentity = kix.cloudIdentity.aws {
#       roleArn = "arn:aws:iam::111122223333:role/load-balancer-controller";
#     };
#     config = {
#       clusterName = "my-cluster";
#       region = "eu-central-1";
#       vpcId = "vpc-0123456789abcdef0";
#     };
#   };
#
# IAM: `out.iamPolicies` holds upstream's policy for the role's AWS
# partition, with one statement limited to `vpcId` as upstream recommends.
# Kix creates nothing in AWS.
#
# Subnets: the controller picks subnets by the tags
# kubernetes.io/role/elb (internet-facing) and
# kubernetes.io/role/internal-elb (internal). An ALB needs subnets in two
# availability zones.
#
# Which object makes which load balancer:
#   Service of type LoadBalancer  a Network Load Balancer, when its
#       spec.loadBalancerClass is `out.loadBalancerClass`. Kubernetes accepts
#       the class only when it creates the Service. A Service without a class
#       goes to the AWS cloud provider of the cluster, which creates a
#       Classic Load Balancer. Upstream sets the class with a mutating
#       webhook. This package leaves that webhook out, because the Service in
#       the cluster would then differ from the one Kix rendered. Kix warns
#       about a Service without the class.
#   Ingress of class `out.ingressClassName`  an Application Load Balancer
#       for each Ingress, or one for all with `ingressClass.params.group`.
#   Gateway of class `out.gatewayClassNames.alb` or `.nlb`  one load
#       balancer for each Gateway.
#
# TLS on an Application Load Balancer uses certificates in AWS Certificate
# Manager (ACM). The controller ignores `tls.secretName` of an Ingress. For
# certificates from cert-manager, run traefik or envoy-gateway behind a
# Network Load Balancer.
#
# Pod readiness gates: in a namespace labelled
# elbv2.k8s.aws/pod-readiness-gate-inject=enabled, a webhook adds a readiness
# gate to new pods, so a rolling update waits until the load balancer sends
# traffic to the new pod. It changes pods, which Kix does not compare, and
# leaves the Deployment as rendered. While the controller is down, pods start
# without the gate. The gate does not help an NLB whose zone has only one
# pod: with maxSurge 0 that zone has no pod for a moment, so the NLB needs
# cross-zone load balancing. The controller leaves that off, as AWS does.
#
# Not for a cluster with EKS Auto Mode, which creates load balancers itself.
#
# Left out: the QUIC, ALB target control, and Global Accelerator features,
# with their webhooks and CRDs.
#
# Deleting: the controller puts a finalizer on each Service, Ingress, and
# Gateway, and removes it after it has deleted the load balancer, its target
# groups, and its security groups. An object that names one of the classes in
# `out.classNames` depends on the controller, so `kix deploy --prune`
# deletes the object first and the controller last. The controller keeps the
# ID of its shared security group (k8s-traffic-...) only in memory, so a
# restart during the removal leaves that group in AWS.
# Removing the controller by hand first leaves objects that cannot be
# deleted and load balancers that keep costing money.
#
# Changes that replace a load balancer: scheme and type cannot be changed in
# AWS, so the controller creates a new load balancer with a new DNS name.
#
# Replicas: one leads, and all serve the webhooks. One replica at
# availability none and pod, two from node up. While no replica runs, load
# balancers keep serving but new pods get no traffic from them.
#
# Alerts, with `metrics.enabled` and a prometheus dependency:
#   AWSLoadBalancerControllerDown (critical)     no replica answers a scrape.
#   AWSLoadBalancerNotReconciled (warning)       one object keeps failing.
#   AWSLoadBalancerControllerReconcileErrors (warning)
#                                                reconciles of one kind fail.
#
# `out`:
#   out.loadBalancerClass      the class for a Service of type LoadBalancer.
#   out.ingressClassName       the IngressClass.
#   out.externalRouter         for kix.expose: `scheme` is "https" when
#                              `ingressClass.params` names a certificate, else
#                              "http"; `annotations` go on each Ingress.
#   out.gatewayClassNames.alb, out.gatewayClassNames.nlb
#                              the GatewayClasses, or null without gatewayApi.
#   out.crds                   handles for TargetGroupBinding,
#                              IngressClassParams, LoadBalancerConfiguration,
#                              TargetGroupConfiguration, and
#                              ListenerRuleConfiguration.
#   out.iamPolicies            policy name to IAM policy.
#   out.version                the version `image.tag` names.
#
# Upgrades: move `release` here and the tags in crds/, rbac/, and
# iam/sources.txt, run `uv run scripts/vendor-crds.py
# aws-load-balancer-controller`, and compare the webhooks with
# helm/aws-load-balancer-controller/templates/webhook.yaml. Update the role
# in AWS before the deploy when `out.iamPolicies` changed.
#
# root = the Deployment.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "3.8.0";

  name = scope.instanceName;
  ns = scope.namespaceName;

  vendored = file: (builtins.fromJSON (builtins.readFile (./crds + "/${file}.json"))).spec;
  iamPolicies = import ./iam.nix { inherit lib; };

  # The class for which the controller makes Network Load Balancers
  # (--load-balancer-class, pkg/config/runtime_config.go and
  # controllers/service).
  loadBalancerClass = "service.k8s.aws/nlb";

  # Defaults of --metrics-bind-addr, --health-probe-bind-addr, and
  # --webhook-bind-port (pkg/config/runtime_config.go), and the directory
  # controller-runtime reads the certificate from.
  metricsPort = 8080;
  healthPort = 61779;
  webhookPort = 9443;
  certDir = "/tmp/k8s-webhook-server/serving-certs";

  # The user of the image (Dockerfile) and of upstream's chart.
  uid = 65532;

  # Plain names: the Deployment mounts the Certificate's Secret and the
  # Service selects the Deployment's pods, so a reference to the Service
  # would close a cycle.
  webhookServiceName = "${name}-webhook";
  certificateName = "${name}-webhook";
  certSecretName = "${name}-webhook-tls";
  metricsServiceName = "${name}-metrics";

  # Tag keys the controller uses to find its own resources
  # (trackingTagKeys in pkg/config/controller_config.go). It exits when
  # --default-tags has one.
  trackingTags = [
    "elbv2.k8s.aws/cluster"
    "elbv2.k8s.aws/resource"
    "ingress.k8s.aws/stack"
    "ingress.k8s.aws/resource"
    "service.k8s.aws/stack"
    "service.k8s.aws/resource"
    "gateway.k8s.aws.nlb/resource"
    "gateway.k8s.aws.nlb/stack"
    "gateway.k8s.aws.alb/resource"
    "gateway.k8s.aws.alb/stack"
  ];

  controllerCredentials =
    controllerIdentity:
    let
      credentials = kix.cloudIdentity.use {
        inherit scope;
        dep = controllerIdentity;
        cloud = "aws";
        supportedClouds = [ "aws" ];
        arg = "controllerIdentity";
      };
    in
    if credentials.secret != null then
      scope.fail {
        dependency = "controllerIdentity";
        message = "`deps.controllerIdentity` is a Secret instance, but this package gives the AWS Load Balancer Controller an IAM role and reads no access keys.";
        fix = "Set `deps.controllerIdentity = kix.cloudIdentity.aws { roleArn = \"arn:aws:iam::<account>:role/<role>\"; };`.";
      }
    else
      credentials;
in
{
  meta = {
    version = release;
    description = "AWS Load Balancer Controller, which creates Network and Application Load Balancers for Services, Ingresses, and Gateways on Amazon EKS";
    owner = "platform";
    classes = [
      "GatewayClass"
      "IngressClass"
      "LoadBalancerClass"
    ];
    scope = "cluster";
    roles = [ "loadBalancer" ];
    defaultAliases = [ "awsLoadBalancerController" ];
    conflictsWith = [
      {
        key = "cluster:aws-load-balancer-controller";
        reason = "Two controllers would change the same load balancers.";
      }
    ];
    # Annotations on Services and Ingresses, and labels on namespaces
    # (pkg/annotations/constants.go and the chart's webhook.yaml).
    annotationDomains = [
      "alb.ingress.kubernetes.io"
      "service.beta.kubernetes.io"
      "elbv2.k8s.aws"
    ];
    # The Ingress webhook uses matchConditions, which older API servers drop,
    # so it would then refuse every Ingress while the controller is down.
    k8s = {
      minVersion = "1.28";
      reason = "The webhook for Ingresses is limited to one IngressClass with `matchConditions`, which Kubernetes supports by default from 1.28";
    };
    network.intents = {
      webhooks.ingress = [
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
      # The EC2, Elastic Load Balancing, ACM, WAF, and Shield APIs.
      awsApi.egress = [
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
  };

  options = {
    image = kix.options.image {
      repository = "public.ecr.aws/eks/aws-load-balancer-controller";
      tag = "v${release}";
      digest = "sha256:60c0aa5c56bbe7b5120434443696001faf2dfb5346fde520fc0503fb2a8e53ad";
    };

    clusterName = lib.mkOption {
      type = lib.types.strMatching "[0-9A-Za-z][A-Za-z0-9_-]{0,99}";
      example = "my-cluster";
      description = "Name of the EKS cluster in AWS (`--cluster-name`). The controller tags every load balancer with it and finds them again by the tag. After a change on a running cluster, it no longer finds the load balancers it made.";
    };

    region = lib.mkOption {
      type = lib.types.strMatching "[a-z]+(-[a-z]+)+-[0-9]+";
      example = "eu-central-1";
      description = "AWS region of the cluster (`--aws-region`).";
    };

    vpcId = lib.mkOption {
      type = lib.types.strMatching "vpc-[0-9a-f]+";
      example = "vpc-0123456789abcdef0";
      description = "ID of the cluster's VPC (`--aws-vpc-id`). `out.iamPolicies` lets the controller change security group rules only in this VPC.";
    };

    tags = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        team = "platform";
      };
      description = "AWS tags for every load balancer, target group, listener, and security group the controller creates (`--default-tags`). They win over the tags an object sets itself.";
    };

    defaultScheme = lib.mkOption {
      type = lib.types.enum [
        "internal"
        "internet-facing"
      ];
      default = "internal";
      description = "Scheme of a load balancer whose object names none (`--default-load-balancer-scheme`). AWS cannot change the scheme of a load balancer, so after a change here the controller replaces every load balancer that uses the default, with a new DNS name.";
    };

    defaultTargetType = lib.mkOption {
      type = lib.types.enum [
        "ip"
        "instance"
      ];
      default = "ip";
      description = "Where a load balancer sends traffic when its object does not say (`--default-target-type`). With `ip` it connects to the pods, which needs pod addresses from the VPC, as the Amazon VPC CNI gives them. With `instance` it connects to a node port of every node, and the Service must be of type `NodePort` or `LoadBalancer`.";
    };

    ingressClass = {
      name = lib.mkOption {
        type = lib.types.strMatching "[a-z0-9]([-a-z0-9.]*[a-z0-9])?";
        default = "alb";
        description = "Name of the IngressClass, which an Ingress sets in `spec.ingressClassName`.";
      };
      params = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        example = {
          scheme = "internet-facing";
          group.name = "shared";
          certificateArn = [ "arn:aws:acm:eu-central-1:111122223333:certificate/0123abcd" ];
        };
        description = "`spec` of the IngressClassParams, which applies to every Ingress of the class and wins over an Ingress's annotations. With `group.name`, all Ingresses share one load balancer. With `certificateArn`, they serve HTTPS on port 443.";
      };
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--enable-wafv2=false" ];
      description = "Extra controller flags. Flags that the package sets from its options are refused.";
    };

    env = kix.options.env // {
      description = "Extra environment variables for the controller, such as `HTTPS_PROXY`.";
    };

    # Upstream's requests and memory limit (config/controller). Upstream
    # limits the CPU to 200m, which would slow the webhooks down while the
    # controller reconciles many objects, so the limit here is one core.
    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "200Mi";
      };
      limits = {
        cpu = "1";
        memory = "500Mi";
      };
    };

    webhookCheck.image = kix.options.image {
      repository = "registry.k8s.io/kubectl";
      tag = "v1.37.1";
      digest = "sha256:b7cab618e281b1ee7484e7b706a96e2135fbb6e072c2a573a7dab4e87d7f2385";
      description = "Image of the webhook-check Job. Its entrypoint must be kubectl.";
    };

    metrics = kix.options.monitor;
  };

  assertions =
    { config, deps, ... }:
    let
      reservedTags = builtins.filter (key: builtins.elem key trackingTags) (
        builtins.attrNames config.tags
      );
      # --default-tags is a list of key=value pairs with commas between them.
      unwritableTags = builtins.filter (
        key: lib.hasInfix "," key || lib.hasInfix "=" key || lib.hasInfix "," config.tags.${key}
      ) (builtins.attrNames config.tags);
    in
    [
      (kix.image.checkRelease {
        inherit (config) image;
        release = "v${release}";
        reason = "this package's CustomResourceDefinitions, roles, IAM policies, and webhooks are from AWS Load Balancer Controller ${release}";
        fix = "To update the package itself in Kix, follow the upgrade steps at the top of kix/packages/experimental/aws-load-balancer-controller/default.nix.";
      })
      {
        assertion = (deps.controllerIdentity or null) != null;
        dependency = "controllerIdentity";
        message = "`deps.controllerIdentity` is not set. The AWS Load Balancer Controller needs an IAM role to create load balancers.";
        fix = "Set `deps.controllerIdentity = kix.cloudIdentity.aws { roleArn = \"arn:aws:iam::<account>:role/<role>\"; };`.";
      }
      {
        assertion = reservedTags == [ ];
        option = "tags";
        message = "`tags` sets ${lib.concatStringsSep ", " reservedTags}. The controller uses these tags to find its own load balancers and exits when they are in its default tags.";
        fix = "Remove ${lib.concatStringsSep ", " reservedTags} from `tags`.";
      }
      {
        assertion = unwritableTags == [ ];
        option = "tags";
        message = "`tags` has a comma or an equals sign in ${lib.concatStringsSep ", " unwritableTags}. The controller reads its default tags as `key=value` pairs separated by commas, so it would read these wrongly.";
        fix = "Write the tag without the comma, and without an equals sign in its key.";
      }
    ];

  build = [
    (
      {
        self,
        config,
        certManager,
        controllerIdentity ? null,
        gatewayApi ? null,
        prometheus ? null,
        ...
      }:
      let
        inherit (scope.rbac) mkClusterRoleSet mkRoleSet;
        credentials = controllerCredentials controllerIdentity;

        servesGateways = gatewayApi != null;
        # What the controller looks for at start
        # (pkg/gateway/crddetect/gateway_feature_flags.go).
        gatewayCrds =
          if servesGateways then
            kix.contracts.experimental.gatewayApi.helpers.crdsFor {
              inherit scope gatewayApi;
              kinds = [
                "GatewayClass"
                "Gateway"
                "HTTPRoute"
                "GRPCRoute"
                "TLSRoute"
                "TCPRoute"
                "UDPRoute"
                "ReferenceGrant"
                "ListenerSet"
              ];
              # TCPRoute and UDPRoute are v1 from this release on.
              minVersion = "1.6";
            }
          else
            { };

        certCrds =
          certManager.out.crds or (scope.fail {
            dependency = "certManager";
            message = "The certManager dependency has no `out.crds`, as with an import.";
            fix = "Set `deps.certManager = ref.<namespace>.<instance>;` to a cert-manager instance that Kix manages.";
          });

        subjects = [
          {
            kind = "ServiceAccount";
            name = self.serviceAccount.out.name;
            namespace = ns;
          }
        ];

        fromOption = option: {
          from = "the ${option} option";
          fix = "Remove it from extraArgs and set ${option} instead.";
        };
        onOff = value: if value then "true" else "false";
        gate = feature: "${feature}=${onOff servesGateways}";

        args = kix.mergeArgs {
          inherit scope;
          parser = "gnu";
          args = [
            ({ flags = [ "--cluster-name=${config.clusterName}" ]; } // fromOption "clusterName")
            ({ flags = [ "--aws-region=${config.region}" ]; } // fromOption "region")
            (
              {
                flags = [ "--aws-vpc-id=${config.vpcId}" ];
                names = [ "--aws-vpc-tags" ];
              }
              // fromOption "vpcId"
            )
            ({ flags = [ "--ingress-class=${config.ingressClass.name}" ]; } // fromOption "ingressClass.name")
            (
              {
                flags = [ "--default-load-balancer-scheme=${config.defaultScheme}" ];
              }
              // fromOption "defaultScheme"
            )
            (
              {
                flags = [ "--default-target-type=${config.defaultTargetType}" ];
              }
              // fromOption "defaultTargetType"
            )
            (
              {
                flags = lib.optional (config.tags != { }) (
                  "--default-tags="
                  + lib.concatStringsSep "," (lib.mapAttrsToList (key: value: "${key}=${value}") config.tags)
                );
                names = [ "--default-tags" ];
              }
              // fromOption "tags"
            )
            {
              # Set in both cases, so that adding or removing the dependency
              # restarts the controller, which looks for the CRDs only once.
              flags = [
                "--feature-gates=${
                  lib.concatMapStringsSep "," gate [
                    "ALBGatewayAPI"
                    "NLBGatewayAPI"
                    "GatewayListenerSet"
                  ]
                }"
              ];
              from = "the gatewayApi dependency. This package has no CRDs or webhooks for the controller's other features";
              fix = "Remove it from extraArgs.";
            }
            {
              flags = [
                "--metrics-bind-addr=:${toString metricsPort}"
                "--health-probe-bind-addr=:${toString healthPort}"
                "--webhook-bind-port=${toString webhookPort}"
              ];
              names = [
                "--webhook-cert-dir"
                "--webhook-cert-file"
                "--webhook-key-file"
              ];
              reason = "the probes, Services, network policy, and certificate mount of this package use these values.";
            }
            {
              names = [
                "--enable-leader-election"
                "--leader-election-id"
                "--leader-election-namespace"
              ];
              reason = "this package grants access to one leader election lease in its own namespace.";
            }
            {
              names = [ "--load-balancer-class" ];
              reason = "this package publishes ${loadBalancerClass} to other packages.";
            }
          ];
        } config.extraArgs;

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            owned = [ ];
          } config.env
        );

        webhook =
          {
            name,
            path,
            ...
          }@entry:
          removeAttrs entry [ "path" ]
          // {
            admissionReviewVersions = [ "v1" ];
            clientConfig.service = {
              name = self.webhookService.out.name;
              namespace = ns;
              inherit path;
              port = 443;
            };
            failurePolicy = entry.failurePolicy or "Fail";
            sideEffects = "None";
          };
        onWrite = apiGroup: apiVersion: resource: [
          {
            apiGroups = [ apiGroup ];
            apiVersions = [ apiVersion ];
            operations = [
              "CREATE"
              "UPDATE"
            ];
            resources = [ resource ];
          }
        ];
        # cainjector reads the Certificate named here and writes its CA into
        # every entry's caBundle.
        injectCa."cert-manager.io/inject-ca-from" = "${ns}/${certificateName}";

        # A dry-run create of an IngressClassParams succeeds only when the API
        # server can call the webhook and trusts its certificate. kubectl
        # exits non-zero otherwise, and the Job tries again.
        checkName = "${name}-webhook-check";
        checkLabels."app.kubernetes.io/name" = checkName;
        checkFile = "ingressclassparams.json";
        checkObject = builtins.toJSON {
          apiVersion = "elbv2.k8s.aws/v1beta1";
          kind = "IngressClassParams";
          metadata.generateName = "${checkName}-";
          spec = { };
        };

        probe = path: {
          httpGet = {
            inherit path;
            port = "health";
          };
          timeoutSeconds = 10;
          failureThreshold = 2;
        };

        mkClass = kind: controllerName: {
          name = "aws-${kind}";
          # The controller must run before it can accept the class.
          requires = [
            self.deployment
            self.webhookCheck
          ];
          spec = { inherit controllerName; };
        };
      in
      {
        serviceAccount =
          {
            apiVersion = "v1";
            kind = "ServiceAccount";
            inherit name;
          }
          |> credentials.bind
          |> scope.mkResource;

        clusterRole = mkClusterRoleSet scope {
          inherit subjects;
          roles.${name} = (scope.rbac.vendored ./rbac/clusterrole-controller-role.json).rules;
        };
        leaderElectionRole = mkRoleSet scope {
          inherit subjects;
          roles."${name}-leader-election" =
            (scope.rbac.vendored ./rbac/role-controller-leader-election-role.json).rules;
        };

        crds =
          let
            # Every write of these two kinds calls a webhook.
            checked.crRequires = [ self.webhookCheck ];
            mkCRD =
              file: extra:
              scope.mkCRD (
                {
                  spec = vendored file;
                  holdsData = false;
                  controller = self.deployment;
                  usesAtLeast = _: { };
                }
                // extra
              );
          in
          {
            targetGroupBindings = mkCRD "targetgroupbindings.elbv2.k8s.aws" (
              checked
              // {
                # The webhook refuses a change to these fields
                # (checkImmutableFields in
                # webhooks/elbv2/targetgroupbinding_validator.go).
                replaceOnChange = [
                  "spec.targetGroupARN"
                  "spec.targetType"
                  "spec.ipAddressType"
                  "spec.vpcID"
                ];
                # updateTargetGroupBindingStatusCondition in
                # controllers/elbv2/targetgroupbinding_controller.go.
                readiness.condition = {
                  type = "Ready";
                  status = "True";
                };
              }
            );
            ingressClassParams = mkCRD "ingressclassparams.elbv2.k8s.aws" checked;
            # The controller reads the other two gateway.k8s.aws kinds when a
            # Gateway or a route uses them, and reports errors there.
            loadBalancerConfigurations = mkCRD "loadbalancerconfigurations.gateway.k8s.aws" { };
            targetGroupConfigurations = mkCRD "targetgroupconfigurations.gateway.k8s.aws" { };
            # controllers/gateway/listenerrule_configuration_controller.go
            listenerRuleConfigurations = mkCRD "listenerruleconfigurations.gateway.k8s.aws" {
              readiness = {
                path = "/status/accepted";
                equals = "true";
                failed = [
                  {
                    path = "/status/accepted";
                    equals = "false";
                    rejected = true;
                    message = "/status/message";
                  }
                ];
              };
            };
          };

        issuer = scope.mkCR certCrds.Issuer {
          name = "${name}-selfsigned";
          spec.selfSigned = { };
        };

        certificate = scope.mkCR certCrds.Certificate {
          name = certificateName;
          spec = {
            secretName = certSecretName;
            # The API server calls the webhooks at this name.
            dnsNames = [ "${webhookServiceName}.${ns}.svc" ];
            usages = [ "server auth" ];
            issuerRef = {
              group = "cert-manager.io";
              kind = "Issuer";
              name = self.issuer.out.name;
            };
          };
        };

        webhookService = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = webhookServiceName;
          labels."app.kubernetes.io/component" = "webhook";
          spec = {
            selector = self.deployment.out.selector;
            ports = [
              {
                name = "webhook";
                port = 443;
                targetPort = "webhook";
                protocol = "TCP";
              }
            ];
          };
        };

        mutatingWebhook = scope.mkClusterResource {
          apiVersion = "admissionregistration.k8s.io/v1";
          kind = "MutatingWebhookConfiguration";
          name = "${name}-${ns}";
          annotations = injectCa;
          requires = [ self.certificate ];
          extra.webhooks = [
            (webhook {
              name = "mpod.elbv2.k8s.aws";
              path = "/mutate-v1-pod";
              # Without the readiness gate a pod still runs, so pods must not
              # wait for the controller.
              failurePolicy = "Ignore";
              namespaceSelector.matchLabels."elbv2.k8s.aws/pod-readiness-gate-inject" = "enabled";
              rules = [
                {
                  apiGroups = [ "" ];
                  apiVersions = [ "v1" ];
                  operations = [ "CREATE" ];
                  resources = [ "pods" ];
                }
              ];
            })
            (webhook {
              name = "mtargetgroupbinding.elbv2.k8s.aws";
              path = "/mutate-elbv2-k8s-aws-v1beta1-targetgroupbinding";
              rules = onWrite "elbv2.k8s.aws" "v1beta1" "targetgroupbindings";
            })
          ];
        };

        validatingWebhook = scope.mkClusterResource {
          apiVersion = "admissionregistration.k8s.io/v1";
          kind = "ValidatingWebhookConfiguration";
          name = "${name}-${ns}";
          annotations = injectCa;
          requires = [ self.certificate ];
          extra.webhooks = [
            (webhook {
              name = "vingressclassparams.elbv2.k8s.aws";
              path = "/validate-elbv2-k8s-aws-v1beta1-ingressclassparams";
              rules = onWrite "elbv2.k8s.aws" "v1beta1" "ingressclassparams";
            })
            (webhook {
              name = "vtargetgroupbinding.elbv2.k8s.aws";
              path = "/validate-elbv2-k8s-aws-v1beta1-targetgroupbinding";
              rules = onWrite "elbv2.k8s.aws" "v1beta1" "targetgroupbindings";
            })
            # Upstream's entry matches every Ingress, so Ingresses of other
            # controllers would fail while this controller is down.
            (webhook {
              name = "vingress.elbv2.k8s.aws";
              path = "/validate-networking-v1-ingress";
              matchPolicy = "Equivalent";
              matchConditions = [
                {
                  name = "ingress-class";
                  expression =
                    let
                      class = builtins.toJSON config.ingressClass.name;
                    in
                    ''
                      (has(object.spec.ingressClassName) && object.spec.ingressClassName == ${class})
                      || (has(object.metadata.annotations)
                        && "kubernetes.io/ingress.class" in object.metadata.annotations
                        && object.metadata.annotations["kubernetes.io/ingress.class"] == ${class})
                    '';
                }
              ];
              rules = onWrite "networking.k8s.io" "v1" "ingresses";
            })
          ];
        };

        deployment = scope.mkDeployment {
          inherit name;
          requires =
            builtins.attrValues self.crds
            ++ builtins.attrValues gatewayCrds
            ++ builtins.attrValues self.clusterRole
            ++ builtins.attrValues self.leaderElectionRole;
          spec = {
            replicas = kix.availability.pick availability {
              none = 1;
              pod = 1;
              node = 2;
              zone = 2;
            };
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec = {
                serviceAccount = self.serviceAccount;
                priorityClassName = "system-cluster-critical";
                terminationGracePeriodSeconds = 10;
                enableServiceLinks = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = uid;
                  runAsGroup = uid;
                  fsGroup = uid;
                  seccompProfile.type = "RuntimeDefault";
                };
                nodeSelector."kubernetes.io/os" = "linux";
                tolerations = [
                  {
                    key = "CriticalAddonsOnly";
                    operator = "Exists";
                  }
                ];
                containers = [
                  {
                    name = "controller";
                    image = kix.image.ref config.image;
                    inherit args env;
                    ports = [
                      (kix.port "metrics" metricsPort)
                      (kix.port "webhook" webhookPort)
                      (kix.port "health" healthPort)
                    ];
                    # The readiness check includes the webhook server's
                    # (main.go upstream).
                    livenessProbe = probe "/healthz" // {
                      initialDelaySeconds = 30;
                    };
                    readinessProbe = probe "/readyz" // {
                      initialDelaySeconds = 10;
                    };
                    resources = config.resources;
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      capabilities.drop = [ "ALL" ];
                      readOnlyRootFilesystem = true;
                    };
                    volumeMounts = [
                      {
                        name = "webhook-certificate";
                        mountPath = certDir;
                        readOnly = true;
                      }
                    ];
                  }
                ];
                volumes = [
                  {
                    name = "webhook-certificate";
                    secret.secretName = kix.untrackedRef {
                      kind = "Secret";
                      name = certSecretName;
                      by = self.certificate;
                    };
                  }
                ];
              };
            };
          };
        };

        webhookCheckServiceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          name = checkName;
          labels = checkLabels;
          extra.automountServiceAccountToken = true;
        };

        # A dry-run create needs the create verb. The API server stores
        # nothing.
        webhookCheckRole = mkClusterRoleSet scope {
          subjects = [
            {
              kind = "ServiceAccount";
              name = self.webhookCheckServiceAccount.out.name;
              namespace = ns;
            }
          ];
          labels = checkLabels;
          roles.${checkName} = scope.rbac.grant [
            (scope.rbac.allow [
              "create"
            ] (scope.rbac.group "elbv2.k8s.aws" [ "ingressclassparams" ]).ingressclassparams)
          ];
        };

        webhookCheckManifest = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = checkName;
          labels = checkLabels;
          data.${checkFile} = checkObject;
        };

        webhookCheckMount = kix.mount.configMap self.webhookCheckManifest {
          mountPath = "/check";
          readOnly = true;
        };

        webhookCheck =
          {
            name = checkName;
            labels = checkLabels;
            requires = builtins.attrValues self.webhookCheckRole;
            spec = {
              # The kubelet restarts the container with a growing delay (10 s
              # doubling to 5 min), so eight attempts span about 15 minutes.
              backoffLimit = 8;
              template = {
                metadata = {
                  labels = checkLabels;
                  # The Job runs again when the webhook, or what serves it,
                  # changes.
                  annotations = {
                    "checksum/controller" = self.deployment.out.contentHash;
                    "checksum/webhook-service" = self.webhookService.out.contentHash;
                    "checksum/mutating-webhook" = self.mutatingWebhook.out.contentHash;
                    "checksum/validating-webhook" = self.validatingWebhook.out.contentHash;
                    "checksum/crd" = self.crds.ingressClassParams.out.contentHash;
                  };
                };
                spec = {
                  restartPolicy = "OnFailure";
                  serviceAccount = self.webhookCheckServiceAccount;
                  enableServiceLinks = false;
                  # The image's default user is root; kubectl needs none.
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = uid;
                    runAsGroup = uid;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    {
                      name = "webhook-check";
                      image = kix.image.ref config.webhookCheck.image;
                      args = [
                        "create"
                        "--dry-run=server"
                        "--output=name"
                        "--filename=/check/${checkFile}"
                      ];
                      # kubectl writes its discovery cache under $HOME.
                      env = [
                        {
                          name = "HOME";
                          value = "/tmp";
                        }
                      ];
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        capabilities.drop = [ "ALL" ];
                        readOnlyRootFilesystem = true;
                      };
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
                      volumeMounts = [
                        {
                          name = "tmp";
                          mountPath = "/tmp";
                        }
                      ];
                    }
                  ];
                  volumes = [
                    {
                      name = "tmp";
                      emptyDir = { };
                    }
                  ];
                };
              };
            };
          }
          |> kix.withMounts [ self.webhookCheckMount ]
          |> scope.mkJob;

        ingressClassParams = scope.mkCR self.crds.ingressClassParams {
          inherit (config.ingressClass) name;
          spec = config.ingressClass.params;
        };

        ingressClass = scope.mkClusterResource {
          apiVersion = "networking.k8s.io/v1";
          kind = "IngressClass";
          inherit (config.ingressClass) name;
          # Every write of an Ingress of this class calls a webhook, so an
          # Ingress that reads the class waits for the check too.
          requires = [
            self.deployment
            self.webhookCheck
          ];
          spec = {
            controller = "ingress.k8s.aws/alb";
            parameters = {
              apiGroup = "elbv2.k8s.aws";
              kind = "IngressClassParams";
              name = self.ingressClassParams.out.name;
            };
          };
        };

        # Controller names from pkg/gateway/constants/controller_constants.go.
        gatewayClassAlb =
          if servesGateways then
            scope.mkCR gatewayCrds.GatewayClass (mkClass "alb" "gateway.k8s.aws/alb")
          else
            null;
        gatewayClassNlb =
          if servesGateways then
            scope.mkCR gatewayCrds.GatewayClass (mkClass "nlb" "gateway.k8s.aws/nlb")
          else
            null;

        metricsService =
          if config.metrics.enabled && prometheus != null then
            self.deployment
            |> kix.service.fromWorkload {
              name = metricsServiceName;
              labels."app.kubernetes.io/component" = "metrics";
              ports = [
                {
                  name = "metrics";
                  port = metricsPort;
                  targetPort = "metrics";
                  protocol = "TCP";
                }
              ];
            }
            |> scope.mkResource
          else
            null;

        root = {
          resource = self.deployment;
          requires = [
            self.webhookService
            self.ingressClass
          ]
          ++ builtins.filter (r: r != null) [
            self.gatewayClassAlb
            self.gatewayClassNlb
            self.metricsService
          ];
          postHooks = [ self.webhookCheck ];
          out = {
            # The context makes a Service that reads the class wait for the
            # controller, and be deleted before it.
            loadBalancerClass = scope.augmentEdge [ self.deployment ] loadBalancerClass;
            ingressClassName = self.ingressClass.out.name;
            classNames = {
              LoadBalancerClass = [ (scope.augmentEdge [ self.deployment ] loadBalancerClass) ];
              IngressClass = [ self.ingressClass.out.name ];
              GatewayClass = map (c: c.out.name) (
                builtins.filter (c: c != null) [
                  self.gatewayClassAlb
                  self.gatewayClassNlb
                ]
              );
            };
            # A load balancer with a certificate listens only on HTTPS
            # (computeIngressListenPorts in
            # pkg/ingress/model_build_listener.go).
            externalRouter = {
              scheme = if (config.ingressClass.params.certificateArn or [ ]) != [ ] then "https" else "http";
              # kix.expose creates ClusterIP Services, which only the target
              # type `ip` can reach, whatever `defaultTargetType` says.
              annotations."alb.ingress.kubernetes.io/target-type" = "ip";
              httpsFix = "Set `ingressClass.params.certificateArn` on instance ${ns}/${name} to the ARN of a certificate in AWS Certificate Manager.";
            };
            gatewayClassNames =
              if servesGateways then
                {
                  alb = self.gatewayClassAlb.out.name;
                  nlb = self.gatewayClassNlb.out.name;
                }
              else
                null;
            crds = {
              TargetGroupBinding = self.crds.targetGroupBindings;
              IngressClassParams = self.crds.ingressClassParams;
              LoadBalancerConfiguration = self.crds.loadBalancerConfigurations;
              TargetGroupConfiguration = self.crds.targetGroupConfigurations;
              ListenerRuleConfiguration = self.crds.listenerRuleConfigurations;
            };
            iamPolicies = iamPolicies {
              inherit (config) region vpcId;
              inherit (scope) fail;
              inherit (credentials.identity.value) roleArn;
            };
            version = kix.image.version config.image;
          };
        };
      }
    )

    # DI passes a build function only the arguments its formals name, so
    # the wrapper names every argument kix.monitor reads.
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
        sel = ''namespace="${ns}",service="${metricsServiceName}"'';
        controller = "AWS Load Balancer Controller ${ns}/${name}";
        logs = "Check the logs of Deployment ${ns}/${name}.";
      in
      kix.monitor {
        service = "metricsService";
        alerts = {
          AWSLoadBalancerControllerDown = {
            expr = "sum by (namespace, service) (up{${sel}}) == 0 or absent(up{${sel}})";
            "for" = "10m";
            severity = "critical";
            summary = "The AWS Load Balancer Controller is down.";
            description = "Prometheus could not scrape any replica of the ${controller} for 10 minutes. Load balancers keep sending traffic to the pods they know, but pods that start now get none, and the API server refuses changes to Ingresses of its class. Check the pods of Deployment ${ns}/${name}: the controller exits at start when it cannot use its IAM role.";
          };
          # The metric's own namespace and name labels arrive with the prefix
          # exported_, because the scrape sets a namespace label.
          AWSLoadBalancerNotReconciled = {
            expr = "max by (namespace, service, controller, exported_namespace, name) (awslbc_controller_reconcile_condition{${sel}}) == 0";
            "for" = "15m";
            severity = "warning";
            summary = "An AWS load balancer does not match its Kubernetes object.";
            description = "The ${controller} has failed for 15 minutes to apply {{ if $labels.exported_namespace }}{{ $labels.exported_namespace }}/{{ $labels.name }}{{ else }}every Ingress of group {{ $labels.name }}{{ end }} (controller {{ $labels.controller }}), so its load balancer may be missing or out of date. Run `kubectl describe` on the object to see the error in its events. Common causes are no tagged subnet, a certificate that ACM does not have, or a missing IAM permission.";
          };
          AWSLoadBalancerControllerReconcileErrors = kix.reconcileErrorsAlert {
            selector = sel;
            operator = controller;
            summary = "The AWS Load Balancer Controller is failing to reconcile resources.";
            impact = "load balancers may be missing or out of date";
            nextStep = logs;
          };
        };
      } args
    )
  ];
}
