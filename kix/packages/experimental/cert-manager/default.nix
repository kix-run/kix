# cert-manager: X.509 certificate issuance and renewal for Kubernetes.
#
# Components:
#   controller   reconciles Certificates, CertificateRequests, Issuers,
#                ClusterIssuers, ACME Orders, and Challenges, and creates
#                Certificates for annotated Ingresses and Gateways
#                (controller.nix)
#   webhook      validates and mutates cert-manager objects (webhook.nix)
#   cainjector   copies the webhook's CA into its configurations and into
#                any object annotated for injection (cainjector.nix)
#   API check    a Job that succeeds once the API server admits
#                cert-manager objects (startupapicheck.nix)
#
# The package needs no dependencies and no config:
#
#   instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
#
# Issuers come from the `cluster-issuer` package. With a `prometheus`
# provider in the cluster, the instance also renders metrics Services, three
# ServiceMonitors, and its alerts (`metrics.enabled = false` turns them off).
#
# The six CRDs are vendored from the release (crds.nix). The webhook
# refuses writes until cainjector has injected its CA, so every custom
# resource built from `out.crds.<Kind>` requires the API check, and
# Certificate, CertificateRequest, Issuer, and ClusterIssuer wait for
# Ready=True at deploy. ACME DNS-01 issuance can take longer than
# `kix deploy`'s default timeout; raise `--timeout` on clusters that issue
# through ACME.
#
# One instance per cluster (`meta.onePerCluster`): cert-manager watches every
# namespace, and the CRDs are cluster-scoped.
#
# Upgrades: a deploy moves a cluster from v1.21.3 to v1.22.0 in place.
# Existing certificates and keys stay as they are, except where v1.22.0
# reads a Certificate differently: one whose `nameConstraints` changed
# since it was issued, and one an Ingress or Gateway creates with duplicate
# names or with spaces in `cert-manager.io/alt-names`, are issued again.
# From the next issue on, `algorithm: ECDSA` without `size` gives a P-384
# key (v1.21 gave P-256), and v1.21.3 does not accept that key. To go back,
# deploy the older package with `image.tag = "v1.21.4"`, which does accept
# it. Under v1.21.3, a Certificate with such a key is issued again with a
# P-256 key, or stays not Ready with `rotationPolicy: Never`.
#
# Dependencies:
#   prometheus (optional)          metrics Services, three ServiceMonitors,
#                                  and the alerts.
#   controllerIdentity (optional)  a cloud identity (`kix.cloudIdentity.aws`,
#                                  `gcp`, or `azure`) for the controller's
#                                  ServiceAccount. A Secret is refused: static
#                                  DNS keys go in `deps.issuerCredentials` of
#                                  a cluster-issuer instance.
#
# Cloud DNS-01: a Route 53, Cloud DNS, or Azure DNS solver that sets no
# static key makes the controller call the DNS API with its own credentials.
# cert-manager allows this for ClusterIssuers by default
# (`--cluster-issuer-ambient-credentials`), and the package leaves
# `--issuer-ambient-credentials` off, so a namespaced Issuer cannot use the
# controller's role. Those credentials come from the cloud identity bound to
# the controller's ServiceAccount. With none, they are what the platform
# gives a pod without an identity: on GKE with Workload Identity Federation,
# the ServiceAccount's own principal, and on EKS or AKS, the node's identity
# when pods can reach the instance metadata service.
# Changing the identity restarts the controller pod.
#
#   instances.cert-manager.cert-manager = {
#     package = packages.experimental.cert-manager;
#     deps.controllerIdentity = kix.cloudIdentity.aws {
#       roleArn = "arn:aws:iam::111122223333:role/cert-manager";
#     };
#   };
#
# Network policy: the intents below open egress to issuer endpoints outside
# the cluster on 443, 80, and 53, and admit the API server to the webhook.
# They apply to every workload of the instance. An issuer on another port
# (Vault on 8200, a private ACME server) needs its own policy. The ACME
# HTTP-01 solver pods the controller launches get a policy from `kix.expose`
# for the Ingresses it builds, through cluster-issuer's
# `out.http01SolverSelector`. A Certificate made another way needs a policy
# for the pods `out.operandSelectors.acmesolver` selects, on port 8089. The
# controller's HTTP-01 self-check fetches the challenge through the public
# URL, and where Cilium replaces kube-proxy that request can still be
# dropped under default deny. Prometheus
# scrapes are also dropped under an enforcer, so CertManagerAbsent fires
# there.
#
# Escape hatches: `extraArgs`, `webhook.extraArgs`, and
# `cainjector.extraArgs`; the controller's `env`; the instance's
# `partsOverlays` for placement and exact replica counts.
#
# `out`:
#   out.crds.{Certificate,Issuer,ClusterIssuer,CertificateRequest,Order,Challenge}
#       For `scope.mkCR`; each custom resource requires the API check.
#   out.clusterResourceNamespace
#       The namespace the controller reads ClusterIssuer Secrets from.
#   out.clusterIssuerSpecSchema
#       The ClusterIssuer CRD's `spec` schema.
#   out.operandSelectors.acmesolver
#       The labels of the ACME HTTP-01 solver pods.
#   out.extraImages
#       The ACME HTTP-01 solver image.
#   out.version
#       The cert-manager version `image.tag` names.
#   out.identityCloud
#       The cloud of `deps.controllerIdentity` ("aws", "gcp", "azure"), or
#       null without one.

{ lib, kix, ... }:

let
  common = import ./common.nix { inherit lib; };
  inherit (common) release;

  clusterIssuerCrd =
    (builtins.fromJSON (builtins.readFile ./crds/clusterissuers.cert-manager.io.json)).spec;

  extraArgsOption =
    component: examples:
    lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Flags appended to the ${component} container's arguments${examples}. A
        repeated scalar flag such as `--v` takes the last value; list and map
        flags such as `--feature-gates` accumulate. A flag the package
        derives is refused, and the error says what to do instead.
      '';
    };
in
{
  meta = {
    version = release;
    description = "cert-manager: X.509 certificate management for Kubernetes";
    owner = "platform";
    defaultAliases = [ "certManager" ];
    onePerCluster = "cert-manager watches every namespace, so two would act on the same Certificates.";
    # TLS Ingresses carry `cert-manager.io/cluster-issuer`, stamped by the
    # cluster-issuer package's `out.withCert`. The consumer depends on the
    # cluster-issuer instance and that instance on this package, and the
    # annotation-ownership rule follows that chain.
    annotationDomains = [ "cert-manager.io" ];
    # cert-manager v1.22 states support for Kubernetes 1.34 to 1.38 on its
    # Supported Releases page (cert-manager.io/docs/releases). Its CI kind
    # images (make/kind_images.sh) cover 1.34 to 1.37. The package uses
    # only v1 APIs, and the one CEL rule in the CRDs uses only `has`, which
    # Kubernetes has served since before 1.33. No version is known to fail,
    # so none is refused. Move `supported` with `release`.
    k8s.supported = {
      minVersion = "1.34";
      maxVersion = "1.38";
      source = "cert-manager's Supported Releases page";
    };
    network.intents = {
      # Issuer endpoints are runtime data in Issuer specs: ACME directories
      # and DNS provider APIs on 443, HTTP-01 self-checks on 80, and DNS-01
      # self-checks against authoritative nameservers on 53.
      issuers.egress = [
        {
          to = "world";
          ports = [
            {
              port = 443;
              protocol = "TCP";
            }
            {
              port = 80;
              protocol = "TCP";
            }
            {
              port = 53;
              protocol = "UDP";
            }
            {
              port = 53;
              protocol = "TCP";
            }
          ];
        }
      ];
    };
  };

  options = {
    image = kix.options.image {
      repository = "quay.io/jetstack/cert-manager-controller";
      tag = release;
      digest = "sha256:cf1702d844d598bb53e8a4dd4effe4f841b3794859283f82fb8f450dd0e46802";
      description = "Image of the controller. Its major.minor must match the vendored CRDs and RBAC; the other images follow its tag.";
    };
    # Each component held under 30 MiB on an idle kind cluster. The
    # controller and cainjector requests of 64Mi leave room for their
    # informer caches, which grow with the cluster; the webhook keeps no
    # cache.
    # cert-manager's best-practice guide asks for limits sized to the
    # cluster and publishes no figures.
    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "64Mi";
      };
      limits = {
        cpu = "500m";
        memory = "512Mi";
      };
      description = ''
        Resource requests and limits for the controller container. The
        512Mi memory limit suits a small cluster. The controller caches the
        TLS Secrets its Certificates own, so its memory grows roughly with
        their total size (cert-manager's "Scaling cert-manager" guide); raise
        `limits.memory` on a cluster with many certificates or large RSA keys.
        Each field keeps its default until set, and null removes a default.
      '';
    };
    extraArgs = extraArgsOption "controller" ", such as `--dns01-recursive-nameservers=1.1.1.1:53`, `--dns01-recursive-nameservers-only`, `--enable-gateway-api`, or `--v=4`";
    env = kix.options.env // {
      description = ''
        Extra environment variables for the controller, such as
        `HTTPS_PROXY` and `NO_PROXY` for ACME and DNS provider egress. A
        value is a string, a `fieldRef` source, or a `secretKeyRef` source
        naming a Secret managed outside Kix with `kix.untrackedRef`. The
        package sets `POD_NAMESPACE`.
      '';
    };

    webhook = {
      image = kix.options.image {
        repository = "quay.io/jetstack/cert-manager-webhook";
        tag = release;
        digest = "sha256:22153db422d5069ee492b77d62891e4b8b9ab9dd11f18eaee0ff24d4af89ee5b";
        tagText = "config.image.tag";
        description = "Image of the admission webhook.";
      };
      # The webhook keeps no cache, so its memory stays flat as the cluster
      # grows.
      resources = kix.options.resources {
        requests = {
          cpu = "10m";
          memory = "32Mi";
        };
        limits = {
          cpu = "200m";
          memory = "128Mi";
        };
        description = "Resource requests and limits for the webhook container. Each field keeps its default until set, and null removes a default.";
      };
      securePort = lib.mkOption {
        type = lib.types.port;
        default = 10250;
        description = ''
          Port the webhook serves admission requests on. It sets
          `--secure-port`, the containerPort, and the Service's targetPort.
          Change it where the kubelet holds 10250 on the pod network, as on
          EKS Fargate.
        '';
      };
      extraArgs = extraArgsOption "webhook" "";
    };

    cainjector = {
      image = kix.options.image {
        repository = "quay.io/jetstack/cert-manager-cainjector";
        tag = release;
        digest = "sha256:bdadc8b553f396f148ad62586b573f8faf47a1e4fc4891114374e1ac387aa7ca";
        tagText = "config.image.tag";
        description = "Image of the CA injector.";
      };
      resources = kix.options.resources {
        requests = {
          cpu = "10m";
          memory = "64Mi";
        };
        limits = {
          cpu = "500m";
          memory = "512Mi";
        };
        description = ''
          Resource requests and limits for the CA-injector container. The
          512Mi memory limit suits a small cluster. cainjector's cache grows
          with the Secrets, CRDs, and webhook configurations it watches, so
          raise `limits.memory` on a large one (cert-manager's installation
          best-practice guide, "Scalability"). Each field keeps its default
          until set, and null removes a default.
        '';
      };
      extraArgs = extraArgsOption "cainjector" "";
    };

    startupapicheck.image = kix.options.image {
      repository = "quay.io/jetstack/cert-manager-startupapicheck";
      tag = release;
      digest = "sha256:311055fc234654f6a1fa2d2ab3056e4e50c78bd5bad8874122da53ff19cb151b";
      tagText = "config.image.tag";
      description = "Image of the API-check Job. Its pull policy follows the controller's.";
    };

    operandImages.acmesolver = kix.options.image {
      repository = "quay.io/jetstack/cert-manager-acmesolver";
      tag = release;
      digest = "sha256:e2ee200a9dbff9adc03965c64177513412deae42f7a5b838f75567b58c5b9cbb";
      tagText = "config.image.tag";
      description = "Image of the ACME HTTP-01 solver pods the controller launches (`--acme-http01-solver-image`).";
    };

    metrics = kix.options.monitor;
  };

  # The CRDs and RBAC are vendored from `release`, and a component of
  # another minor release may need objects or permissions this package does
  # not render. A component that keeps the controller's tag is covered by
  # the check on `image.tag`.
  assertions =
    { config, ... }:
    map
      (
        option:
        kix.image.checkRelease {
          image = lib.getAttrFromPath (lib.splitString "." option) config;
          inherit option release;
          reason = "the CRDs and RBAC rules in kix/packages/experimental/cert-manager come from ${release}";
          fix = "To update this package to another version, change release in kix/packages/experimental/cert-manager/common.nix and run uv run scripts/vendor-crds.py cert-manager.";
        }
      )
      (
        [ "image" ]
        ++
          builtins.filter
            (option: (lib.getAttrFromPath (lib.splitString "." option) config).tag != config.image.tag)
            [
              "webhook.image"
              "cainjector.image"
              "startupapicheck.image"
              "operandImages.acmesolver"
            ]
      );

  # A component's tag follows the controller's `image.tag` unless the
  # instance sets that component's tag itself.
  config =
    { config, ... }:
    {
      webhook.image.tag = lib.mkDefault config.image.tag;
      cainjector.image.tag = lib.mkDefault config.image.tag;
      startupapicheck.image = {
        tag = lib.mkDefault config.image.tag;
        pullPolicy = lib.mkDefault config.image.pullPolicy;
      };
      operandImages.acmesolver.tag = lib.mkDefault config.image.tag;
    };

  build = [
    ./crds.nix
    ./controller.nix
    ./webhook.nix
    ./cainjector.nix
    ./startupapicheck.nix

    (
      {
        self,
        config,
        scope,
        controllerIdentity ? null,
        ...
      }:
      {
        root = {
          resource = self.controllerDeployment;
          requires = [
            self.controllerServiceAccount
            self.controllerService
            # Aggregated by label; nothing else depends on them.
            self.clusterViewRole
            self.viewRole
            self.editRole
            self.webhookServiceAccount
            self.webhookService
            self.webhookDeployment
            self.webhookIngressPolicy
            self.mutatingWebhookConfiguration
            self.validatingWebhookConfiguration
            self.cainjectorServiceAccount
            self.cainjectorService
            self.cainjectorDeployment
          ];
          postHooks = [ self.apiCheck ];
          out = {
            version = kix.image.version config.image;
            crds = {
              Certificate = self.crds.certificates;
              Issuer = self.crds.issuers;
              ClusterIssuer = self.crds.clusterIssuers;
              CertificateRequest = self.crds.certificateRequests;
              Order = self.crds.orders;
              Challenge = self.crds.challenges;
            };
            # --cluster-resource-namespace is the pod's namespace.
            clusterResourceNamespace = scope.namespaceName;
            # The cluster-issuer package checks ClusterIssuer specs against
            # it at evaluation.
            clusterIssuerSpecSchema =
              (builtins.head clusterIssuerCrd.versions).schema.openAPIV3Schema.properties.spec;
            # The controller labels the HTTP-01 solver pods it launches in a
            # Certificate's namespace with this set.
            operandSelectors.acmesolver."acme.cert-manager.io/http01-solver" = "true";
            extraImages = [ (kix.image.ref config.operandImages.acmesolver) ];
            # cluster-issuer compares it with the cloud of each keyless DNS-01
            # solver.
            identityCloud = (common.controllerCredentials { inherit kix scope controllerIdentity; }).cloud;
          };
        };
      }
    )

    # DI passes a build function only the arguments its formals name, so
    # each wrapper names every argument kix.monitor reads. The alerts ride
    # on the controller's monitor, whose Service serves the certificate
    # metrics.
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
        # Evaluated only when the rules render, which is also the only case
        # where controllerService exists.
        selector = ''namespace="${scope.namespaceName}",service="${self.controllerService.out.name}"'';
      in
      kix.monitor {
        service = "controllerService";
        port = "http-metrics";
        monitorPart = "controllerMonitor";
        rulesPart = "controllerAlerts";
        alerts = {
          # Fires when the controller target is down or missing. The
          # certificate series below vanish with it, so neither of the other
          # alerts can fire then.
          CertManagerAbsent = {
            expr = kix.targetDownExpr { inherit selector; };
            "for" = "10m";
            severity = "critical";
            summary = "The cert-manager controller has not been scraped for 10 minutes";
            description = "Prometheus has no reachable cert-manager controller target in namespace ${scope.namespaceName}. While the controller is down, certificates are not renewed. Check Deployment ${scope.namespaceName}/${self.controllerDeployment.out.name} and its Prometheus target.";
          };
          # The renewal time is 0 until the certificate is issued once, and
          # CertManagerCertificateNotReady reports that.
          CertManagerCertificateRenewalOverdue = {
            expr = "time() - (certmanager_certificate_renewal_timestamp_seconds{${selector}} > 0) > 0";
            "for" = "1h";
            severity = "warning";
            summary = "A certificate is more than an hour past its renewal time";
            description = "Certificate {{ $labels.exported_namespace }}/{{ $labels.name }} has been past its renewal time for over an hour. Run kubectl describe certificate on it and check its CertificateRequests and Orders.";
          };
          CertManagerCertificateNotReady = {
            expr = ''certmanager_certificate_ready_status{${selector},condition="False"} == 1'';
            "for" = "15m";
            severity = "warning";
            summary = "A certificate has not been Ready for 15 minutes";
            description = "Certificate {{ $labels.exported_namespace }}/{{ $labels.name }} reports Ready=False. Run kubectl describe certificate on it for cert-manager's reason.";
          };
        };
      } args
    )
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      kix.monitor {
        name = "${scope.instanceName}-webhook";
        service = "webhookService";
        monitorPart = "webhookMonitor";
        rulesPart = "webhookAlerts";
      } args
    )
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      kix.monitor {
        name = "${scope.instanceName}-cainjector";
        service = "cainjectorService";
        port = "http-metrics";
        monitorPart = "cainjectorMonitor";
        rulesPart = "cainjectorAlerts";
      } args
    )
  ];
}
