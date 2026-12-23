# Tests for kix/packages/experimental/aws-load-balancer-controller and for the
# library code it relies on: the refusals, the IAM policy per AWS partition,
# the Gateway API switch, the webhooks, the edge and the warning for a
# LoadBalancer Service, kix.expose through a load balancer outside the
# cluster, the version of the vendored sources, and the alert rules.

{
  lib,
  eval,
  kixlib,
  kixKeys,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  alertRulesOf,
  allSelect,
  prometheusStub,
  containerBase,
  ...
}:

let
  controllerPackage = import ../../../packages/experimental/aws-load-balancer-controller;
  certManager = import ../../../packages/experimental/cert-manager;
  clusterIssuer = import ../../../packages/experimental/cluster-issuer;
  gatewayApi = import ../../../packages/experimental/gateway-api;
  name = "aws-load-balancer-controller";

  baseConfig = {
    clusterName = "test";
    region = "eu-central-1";
    vpcId = "vpc-0123abcd";
  };

  clusterWith =
    {
      config ? { },
      roleArn ? "arn:aws:iam::111122223333:role/controller",
      extra ? { },
    }:
    mkCluster [
      (import ../../flavors/eks.nix)
      extra
      {
        instances.cert-manager.cert-manager.package = certManager;
        instances.kube-system.${name} = {
          package = controllerPackage;
          deps.controllerIdentity = kixlib.cloudIdentity.aws { inherit roleArn; };
          config = baseConfig // config;
        };
      }
    ];
  controllerOf = cluster: cluster.instances.kube-system.${name};
  argsOf =
    cluster:
    (builtins.head (byName name (ofKind "Deployment" (manifests cluster)))
    .spec.template.spec.containers).args;

  withGatewayApi.instances.gateway-system.gateway-api.package = gatewayApi;

  hashOf = resource: builtins.unsafeDiscardStringContext resource.out.identityHash;
  dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";

  webDeployment =
    scope:
    scope.mkDeployment {
      name = "web";
      spec = {
        selector.matchLabels = scope.selectorLabels;
        template = {
          metadata.labels = scope.selectorLabels;
          spec.containers = [
            (
              {
                name = "web";
                image = "web:1";
                ports = [ { containerPort = 8080; } ];
              }
              // containerBase
            )
          ];
        };
      };
    };

  # A package with a Deployment and a LoadBalancer Service whose class is `class`, or unset
  # when `class` is null.
  servicePackage = class: {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        deployment = webDeployment scope;
        service = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "web";
          spec = {
            type = "LoadBalancer";
            selector = self.deployment.out.selector;
            ports = [
              {
                port = 80;
                protocol = "TCP";
              }
            ];
          }
          // lib.optionalAttrs (class != null) { loadBalancerClass = class; };
        };
        root = self.service;
      };
  };
  serviceCluster = class: clusterWith { extra.instances.appns.web.package = servicePackage class; };
  serviceWarnings =
    class: map (w: w.rule) (serviceCluster class).instances.appns.web._diagnostics.warnings;

  # A Deployment and Service on 8080, exposed with kix.expose through the
  # controller's IngressClass.
  exposedPackage = {
    meta.version = "test";
    options.ingress = kixlib.options.ingress;
    build = [
      (
        {
          self,
          scope,
          kix,
          ...
        }:
        {
          deployment = webDeployment scope;
          service = self.deployment |> kix.service.fromWorkload { name = "web"; } |> scope.mkResource;
          root = {
            resource = self.service;
            out.url = self.exposure.url;
          };
        }
      )
      (kixlib.expose { service = "service"; })
    ];
  };
  exposedCluster =
    params:
    clusterWith {
      config = {
        ingressClass = { inherit params; };
        defaultTargetType = "instance";
      };
      extra =
        { ref, ... }:
        {
          networkPolicy.enable = true;
          cluster.flavor.eks.networkPolicy = "vpc-cni";
          cluster.network = {
            serviceCidr = "10.100.0.0/16";
            nodeCidrs = [ "192.168.0.0/16" ];
            apiServer.sources = [ { cidr = "192.168.0.0/16"; } ];
          };
          cluster.domain = "test.local";
          instances.cert-manager.issuer = {
            package = clusterIssuer;
            config.spec.selfSigned = { };
          };
          instances.appns.web = {
            package = exposedPackage;
            deps.ingressNginx = ref.kube-system.${name};
            deps.clusterIssuer = ref.cert-manager.issuer;
          };
        };
    };
in
{
  aws-load-balancer-controller-refusals =
    let
      ok = !(evalFails (clusterWith { }));
      refused = {
        trackingTag = clusterWith { config.tags."elbv2.k8s.aws/cluster" = "x"; };
        commaInTag = clusterWith { config.tags.team = "a,b"; };
        otherRelease = clusterWith { config.image.tag = "v3.7.0"; };
        ownedFlag = clusterWith { config.extraArgs = [ "--cluster-name=other" ]; };
        ownedGates = clusterWith { config.extraArgs = [ "--feature-gates=ALBGatewayAPI=true" ]; };
        unknownPartition = clusterWith { roleArn = "arn:aws-moon:iam::111122223333:role/x"; };
      };
      fails =
        cluster:
        evalFails cluster
        || !(builtins.tryEval (builtins.deepSeq (controllerOf cluster).out.iamPolicies true)).success;
      built = builtins.attrNames (lib.filterAttrs (_: c: !(fails c)) refused);
    in
    (ok && built == [ ])
    || throw "${name} refusals: the valid cluster builds: ${builtins.toJSON ok}, not refused: ${builtins.toJSON built}";

  # Each partition gets upstream's document for it, and the one unlimited
  # security group statement is limited to the VPC.
  aws-load-balancer-controller-iam-policy =
    let
      policyFor =
        partition:
        (controllerOf (clusterWith {
          roleArn = "arn:${partition}:iam::111122223333:role/x";
        })).out.iamPolicies.load-balancer-controller;
      vpcStatements = policy: builtins.filter (s: s ? Condition.ArnLike."ec2:Vpc") policy.Statement;
      problems =
        partition:
        let
          policy = policyFor partition;
          text = builtins.toJSON policy;
          foreign = builtins.filter (
            part: lib.hasPrefix "arn:" part && !(lib.hasPrefix "arn:${partition}:" part)
          ) (lib.splitString "\"" text);
        in
        foreign != [ ] || builtins.length (vpcStatements policy) != 1 || builtins.stringLength text > 6144;
      wrong = builtins.filter problems [
        "aws"
        "aws-cn"
        "aws-eusc"
        "aws-iso"
        "aws-iso-b"
        "aws-iso-e"
        "aws-iso-f"
        "aws-us-gov"
      ];
      vpc = (builtins.head (vpcStatements (policyFor "aws"))).Condition.ArnLike."ec2:Vpc";
    in
    (wrong == [ ] && vpc == "arn:aws:ec2:eu-central-1:*:vpc/vpc-0123abcd")
    || throw "${name} IAM policy: wrong for ${builtins.toJSON wrong}, VPC condition ${vpc}";

  # Without the gatewayApi dependency the gateway controllers are off and no
  # GatewayClass renders. With it, both classes wait for the controller.
  aws-load-balancer-controller-gateway-api =
    let
      without = clusterWith { };
      cluster = clusterWith { extra = withGatewayApi; };
      gates = c: lib.findFirst (lib.hasPrefix "--feature-gates=") null (argsOf c);
      classes = ofKind "GatewayClass" (manifests cluster);
      controller = hashOf (controllerOf cluster).raw.deployment;
    in
    (
      gates without == "--feature-gates=ALBGatewayAPI=false,NLBGatewayAPI=false,GatewayListenerSet=false"
      && gates cluster == "--feature-gates=ALBGatewayAPI=true,NLBGatewayAPI=true,GatewayListenerSet=true"
      && ofKind "GatewayClass" (manifests without) == [ ]
      && (controllerOf without).out.gatewayClassNames == null
      &&
        map (c: c.spec.controllerName) classes == [
          "gateway.k8s.aws/alb"
          "gateway.k8s.aws/nlb"
        ]
      && lib.all (c: lib.hasInfix "requires:${controller}" (dependsOn c)) classes
    )
    || throw "${name} Gateway API: ${
      builtins.toJSON {
        without = gates without;
        with' = gates cluster;
        classes = map (c: c.spec) classes;
      }
    }";

  # Pods start while the controller is down, and an Ingress of another class
  # is written without it.
  aws-load-balancer-controller-webhooks =
    let
      ms = manifests (clusterWith {
        config.ingressClass.name = "public";
      });
      entries =
        kind:
        lib.concatMap (c: c.webhooks) (
          builtins.filter (c: lib.hasPrefix name c.metadata.name) (ofKind kind ms)
        );
      all = entries "MutatingWebhookConfiguration" ++ entries "ValidatingWebhookConfiguration";
      entry = suffix: lib.findFirst (e: e.name == "${suffix}.elbv2.k8s.aws") null all;
      ingress = entry "vingress";
      touches =
        resource: builtins.filter (e: builtins.any (r: builtins.elem resource r.resources) e.rules) all;
    in
    (
      (entry "mpod").failurePolicy == "Ignore"
      && (entry "mpod") ? namespaceSelector
      && touches "services" == [ ]
      && lib.hasInfix ''== "public"'' (builtins.head ingress.matchConditions).expression
      && lib.all (e: !(e.clientConfig ? caBundle)) all
    )
    || throw "${name} webhooks: ${builtins.toJSON all}";

  # The API server calls a webhook as soon as its configuration exists, so
  # the configurations wait for the Service and the pods behind it.
  aws-load-balancer-controller-webhooks-wait-for-controller =
    let
      cluster = clusterWith { };
      ms = manifests cluster;
      service = hashOf (controllerOf cluster).raw.webhookService;
      deployment = hashOf (controllerOf cluster).raw.deployment;
      ours = kind: builtins.filter (c: lib.hasPrefix name c.metadata.name) (ofKind kind ms);
      configs = ours "MutatingWebhookConfiguration" ++ ours "ValidatingWebhookConfiguration";
    in
    (
      builtins.length configs == 2
      && lib.all (c: lib.hasInfix service (dependsOn c)) configs
      && lib.hasInfix deployment (dependsOn (byName "${name}-webhook" (ofKind "Service" ms)))
    )
    || throw "${name} webhook order: ${builtins.toJSON (map dependsOn configs)}";

  # An Ingress that reads the class waits for the webhook check, because the
  # API server refuses it until the webhook answers.
  aws-load-balancer-controller-ingress-class-order =
    let
      cluster = clusterWith { };
      ms = manifests cluster;
      check = hashOf (controllerOf cluster).raw.webhookCheck;
      waits = m: lib.hasInfix check (dependsOn m);
      class = byName "alb" (ofKind "IngressClass" ms);
      params = byName "alb" (ofKind "IngressClassParams" ms);
    in
    (waits class && waits params && class.spec.parameters.name == "alb")
    || throw "${name} IngressClass: ${builtins.toJSON { inherit class params; }}";

  # An Ingress and a Gateway that name a class as plain text depend on the
  # controller that serves it, as they do when they read the name from `out`.
  class-name-orders-after-provider =
    let
      named =
        className:
        let
          cluster = clusterWith {
            extra = {
              imports = [ withGatewayApi ];
              instances.appns.web = {
                package.build =
                  { scope, gatewayApi, ... }:
                  rec {
                    ingress = scope.mkResource {
                      apiVersion = "networking.k8s.io/v1";
                      kind = "Ingress";
                      name = "web";
                      spec = {
                        ingressClassName = className "alb";
                        defaultBackend.service = {
                          name = kixlib.untrackedRef "web";
                          port.number = 80;
                        };
                      };
                    };
                    gateway = scope.mkCR gatewayApi.out.crds.Gateway {
                      name = "web";
                      spec = {
                        gatewayClassName = className "aws-nlb";
                        listeners = [
                          {
                            name = "tcp";
                            port = 80;
                            protocol = "TCP";
                          }
                        ];
                      };
                    };
                    root = {
                      resource = ingress;
                      requires = [ gateway ];
                    };
                  };
              };
            };
          };
          object = kind: byName "web" (ofKind kind (manifests cluster));
          edgeTo = part: m: lib.hasInfix (hashOf (controllerOf cluster).raw.${part}) (dependsOn m);
        in
        {
          ingress = edgeTo "ingressClass" (object "Ingress");
          ingressName = (object "Ingress").spec.ingressClassName;
          gateway = edgeTo "gatewayClassNlb" (object "Gateway");
        };
      served = named (class: class);
      other = named (class: "${class}-other");
    in
    (
      served == {
        ingress = true;
        ingressName = "alb";
        gateway = true;
      }
      && !other.ingress
      && !other.gateway
    )
    || throw "class names and their providers: ${builtins.toJSON { inherit served other; }}";

  # A package that declares a class must publish its name, and only known
  # kinds of class exist.
  class-declaration-refusals =
    let
      providing =
        classes: out:
        mkCluster [
          {
            instances.appns = {
              provider.package = {
                meta = { inherit classes; };
                build =
                  { scope, ... }:
                  rec {
                    config = scope.mkResource {
                      apiVersion = "v1";
                      kind = "ConfigMap";
                      name = "provider";
                      data.a = "b";
                    };
                    root = {
                      resource = config;
                      inherit out;
                    };
                  };
              };
              web.package.build =
                { scope, ... }:
                rec {
                  root = ingress;
                  ingress = scope.mkResource {
                    apiVersion = "networking.k8s.io/v1";
                    kind = "Ingress";
                    name = "web";
                    spec = {
                      ingressClassName = "test";
                      defaultBackend.service = {
                        name = kixlib.untrackedRef "web";
                        port.number = 80;
                      };
                    };
                  };
                };
            };
          }
        ];
      got = {
        valid = evalFails (providing [ "IngressClass" ] { classNames.IngressClass = [ "test" ]; });
        unpublished = evalFails (providing [ "IngressClass" ] { });
        unknownKind = evalFails (providing [ "StorageClass" ] { classNames.StorageClass = [ "test" ]; });
      };
    in
    got == {
      valid = false;
      unpublished = true;
      unknownKind = true;
    }
    || throw "meta.classes refusals: ${builtins.toJSON got}";

  # A Service of the provider's class depends on the provider, even when the
  # class is a plain string. A Service without a class gets a warning, and a
  # Service of another class gets neither.
  load-balancer-class-provider =
    let
      edge =
        class:
        let
          cluster = serviceCluster class;
        in
        lib.hasInfix (hashOf (controllerOf cluster).raw.deployment) (
          dependsOn (byName "web" (ofKind "Service" (manifests cluster)))
        );
      warned = class: builtins.elem "library.loadBalancerClassMissing" (serviceWarnings class);
      got = {
        served = {
          edge = edge "service.k8s.aws/nlb";
          warned = warned "service.k8s.aws/nlb";
        };
        other = {
          edge = edge "example.com/other";
          warned = warned "example.com/other";
        };
        missing = {
          edge = edge null;
          warned = warned null;
        };
      };
    in
    got == {
      served = {
        edge = true;
        warned = false;
      };
      other = {
        edge = false;
        warned = false;
      };
      missing = {
        edge = false;
        warned = true;
      };
    }
    || throw "loadBalancerClass and its provider: ${builtins.toJSON got}";

  # Behind a load balancer outside the cluster, the pods accept connections
  # from outside on the routed port only, and the certificate of the load
  # balancer decides the scheme of the URL. A cluster issuer that this leaves
  # unused raises a warning. The Ingress asks for the target type that works
  # with its ClusterIP Service.
  expose-external-router =
    let
      plain = exposedCluster { };
      tls = exposedCluster { certificateArn = [ "arn:aws:acm:eu-central-1:1:certificate/x" ]; };
      url = cluster: builtins.unsafeDiscardStringContext cluster.instances.appns.web.out.url;
      policy = byName "web-from-ingress-controller" (ofKind "NetworkPolicy" (manifests plain));
      ingress = byName "web" (ofKind "Ingress" (manifests tls));
      warningsOf = cluster: map (w: w.rule) cluster.instances.appns.web._diagnostics.warnings;
      warnings = warningsOf plain;
      issuerUnused = cluster: builtins.elem "library.clusterIssuerUnused" (warningsOf cluster);
    in
    (
      url plain == "http://web.test.local"
      && url tls == "https://web.test.local"
      && policy != null
      && lib.hasInfix "0.0.0.0/0" (builtins.toJSON policy.spec.ingress)
      && lib.concatMap (r: map (p: p.port) r.ports) policy.spec.ingress == [ 8080 ]
      && !(ingress.spec ? tls && ingress.spec.tls != [ ])
      && !(builtins.elem "library.routePolicyMissing" warnings)
      && ingress.metadata.annotations."alb.ingress.kubernetes.io/target-type" == "ip"
      &&
        builtins.fromJSON ingress.metadata.annotations.${kixKeys.readiness} == {
          path = "/status/loadBalancer/ingress";
          present = true;
        }
      && issuerUnused plain
      && !(issuerUnused tls)
    )
    || throw "kix.expose through an external router: ${
      builtins.toJSON {
        urls = [
          (url plain)
          (url tls)
        ];
        inherit policy warnings;
        ingress = ingress.spec;
      }
    }";

  # Every sources.txt names the package's release.
  aws-load-balancer-controller-sources-match-release =
    let
      dir = ../../../packages/experimental/aws-load-balancer-controller;
      inherit
        (eval.callPackagePhase1 {
          package = controllerPackage;
          scope = {
            instanceName = name;
            namespaceName = "kube-system";
          };
        })
        meta
        ;
      urls =
        lib.concatMap
          (
            kind:
            builtins.filter (lib.hasPrefix "https://") (
              lib.splitString "\n" (builtins.readFile (dir + "/${kind}/sources.txt"))
            )
          )
          [
            "crds"
            "rbac"
            "iam"
          ];
      stray = builtins.filter (u: !(lib.hasInfix "/v${meta.version}/" u)) urls;
    in
    (urls != [ ] && stray == [ ])
    || throw "${name} ${meta.version}: URLs at another release: ${builtins.toJSON stray}";

  aws-load-balancer-controller-alerts =
    let
      rulesWith =
        enabled:
        alertRulesOf "PrometheusRule" name (
          manifests (clusterWith {
            config.metrics.enabled = enabled;
            extra.instances.monitoring.prometheus.package = prometheusStub;
          })
        );
      rules = rulesWith true;
    in
    (
      allSelect ''namespace="kube-system",service="${name}-metrics"'' rules
      && builtins.length (builtins.attrNames rules) == 3
      && rulesWith false == null
    )
    || throw "${name} alerts: ${builtins.toJSON rules}";
}
