# external-secrets: External Secrets Operator, which syncs secrets from
# external stores (Vault, cloud secret managers, and others) into
# Kubernetes Secrets.
#
# The package renders three Deployments of one image: the controller, the
# admission webhook, and the cert-controller. It also renders their
# ServiceAccounts and RBAC, the 25 custom resource definitions of the
# release (crds/, from upstream's deploy/crds/bundle.yaml), the webhook
# Service, two ValidatingWebhookConfigurations, an empty Secret for the
# webhook's certificate, and a webhook check Job.
#
# The cert-controller writes a CA and a serving certificate into that
# Secret and the CA into the `caBundle` of each webhook entry. Kix renders
# the entries without `caBundle`, so the two never write the same field.
# The webhook validates ExternalSecrets, SecretStores, and
# ClusterSecretStores with failurePolicy Fail, and the API server refuses
# those writes until the CA is in place. Every custom resource built from
# `out` therefore requires the check Job, which succeeds once the API server
# admits a server-side dry-run create of an ExternalSecret and of a
# SecretStore.
#
# The controller reads and writes Secrets in every namespace, reads
# ConfigMaps, and mints ServiceAccount tokens (for the Kubernetes provider
# and Kubernetes auth methods), as upstream's chart grants by default.
# Every instance watches every namespace and the webhook configurations are
# cluster-wide, so a cluster runs one: `conflictsWith` refuses a second
# instance.
#
# Minimal instance:
#
#   instances.external-secrets.external-secrets.package = packages.experimental.external-secrets;
#
# Dependencies:
#   prometheus (optional)  metrics Services, ServiceMonitors, and alert
#                          rules for the three components while
#                          `metrics.enabled`.
#   controllerCredentials  a cloud identity (`kix.cloudIdentity.aws`,
#     (optional)           `gcp`, `azure`) for the controller's
#                          ServiceAccount. A Secret instance is refused.
#
# Cloud identity: a store whose provider is AWS, Google Cloud Secret
# Manager, or Azure Key Vault, and that names no ServiceAccount of its own,
# calls the cloud as the controller's ServiceAccount. The package binds the
# identity in controllerCredentials to that ServiceAccount, and every
# controller pod gets the mechanism's pod labels and a
# `checksum/cloud-identity` stamp. The store selects this mode in its own
# spec: an AWS store sets no `auth`, a `gcpsm` store sets no `auth`, and an
# `azurekv` store sets `authType: WorkloadIdentity` and no
# `serviceAccountRef`. Every store in the cluster that names no credentials
# then acts as this identity, so any namespace that can create a SecretStore
# can read what the role can read. Without controllerCredentials, such a
# store uses whatever credentials the controller pods find, such as the
# node's role.
#
#   instances.external-secrets.external-secrets = {
#     package = packages.experimental.external-secrets;
#     deps.controllerCredentials = kix.cloudIdentity.aws {
#       roleArn = "arn:aws:iam::111122223333:role/external-secrets";
#     };
#   };
#
# `out.identityCloud` is the identity's cloud (`"aws"`, `"gcp"`, `"azure"`),
# or null without one. `out.mkSecretStore` and `out.mkClusterSecretStore`
# refuse a store that uses the controller's credentials for another cloud
# than the identity's. Without an identity, any such store builds.
#
# A store may instead reference a ServiceAccount of its own
# (`auth.jwt.serviceAccountRef` for AWS, `auth.workloadIdentity` for Google
# Cloud, `serviceAccountRef` for Azure), which upstream recommends when
# several teams share the controller. The controller then reads that
# ServiceAccount's annotations and requests its token itself. No pod runs as
# it, so the cluster's cloud identity mechanism plays no part, and Kix's
# cloud identities do not apply. The consumer package writes the
# annotations External Secrets reads on the ServiceAccount it builds, as
# plain annotations: `eks.amazonaws.com/role-arn` on AWS,
# `iam.gke.io/gcp-service-account` on Google Cloud, and
# `azure.workload.identity/client-id` (with `azure.workload.identity/tenant-id`
# or the store's `tenantId`) on Azure. The eks, gke, gke-autopilot, and aks
# flavors declare their own cloud's annotation domain. On another cluster,
# add the domain to `scorecard.knownAnnotationDomains`.
# The package does not declare them, because a package that declares a
# domain owns it, and every other package that writes it would then have
# to depend on external-secrets.
#
# Network policy: the intents open TCP 443 to destinations outside the
# cluster for provider APIs, and admit the API server to TCP 10250 for the
# webhook. Package intents apply to every workload of the instance. The
# SecretStore and ClusterSecretStore definitions declare that the
# controller dials the provider, so a store whose spec carries a Kix
# Service address (`openbao.out.externalSecretsProvider`) opens the
# controller's egress to that Service and the Service's ingress from the
# controller. A provider outside the cluster on another port, or one
# inside it written as a literal address, needs a
# `networkPolicy.platformIntents` entry for the controller's pods. A
# controller identity needs no entry: Kix opens the node-local address that
# gives the credentials (the EKS Pod Identity agent, the GKE metadata
# server) to the pods that carry the identity.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, one
# PrometheusRule per component: `<instance>-alerts` for the controller,
# `<instance>-webhook-alerts`, and `<instance>-cert-controller-alerts`.
#   ExternalSecretsControllerDown (warning)      no controller replica
#                                                answers a scrape, so no
#                                                ExternalSecret is refreshed.
#   ExternalSecretNotReady (warning)             an ExternalSecret's Ready
#                                                condition is False: its
#                                                sync fails.
#   ExternalSecretsSecretStoreNotReady (warning) a SecretStore fails
#                                                validation against its
#                                                provider.
#   ExternalSecretsClusterSecretStoreNotReady    the same for a
#     (warning)                                  ClusterSecretStore.
#   ExternalSecretsWebhookDown (warning)         no webhook replica answers,
#                                                so the API server refuses
#                                                ExternalSecret and store
#                                                writes.
#   ExternalSecretsCertControllerDown (warning)  no cert-controller replica
#                                                answers, so nothing renews
#                                                the webhook certificate or
#                                                restores its CA.
# PushSecrets, ClusterExternalSecrets, and generators have no alert; their
# status conditions name failures. Fewer ready replicas than desired and
# crash loops are left to prometheus-default-rules.
#
# Upgrades: v3.0.0 takes over directly from v2.15.0, which was upstream's
# last 2.x minor. Its CRDs drop the v1beta1 version of ExternalSecret,
# ClusterExternalSecret, SecretStore, and ClusterSecretStore, and keep v1
# with new optional fields. The API server refuses a CRD without v1beta1
# while `status.storedVersions` lists it, as it does in a cluster that first
# installed External Secrets before v0.16.0. `kix deploy` then stops in its
# dry run and applies nothing. Rewrite the stored objects first, as upstream's
# docs/guides/migration-3.0.md describes. The new controller reconciles the
# objects v2.15.0 left behind and keeps the Secrets they wrote. It refuses
# some settings of the Kubernetes, BeyondTrust, Akeyless, and Doppler
# providers and of the MFA generator that v2.15.0 accepted or ignored. The
# Secrets of a refused store stay and are no longer refreshed. The controller
# sets no finalizers on namespaces or ClusterExternalSecrets and removes those
# v2.15.0 set. It does not start with `--tls-min-version=1.0` or `1.1` in
# `extraArgs`. Going back works. Deploying the v2.15.0 package restores the
# old CRDs and controller, which read the objects v3.0.0 left behind and set
# the finalizers again. The API server then drops fields that only the v3.0.0
# CRDs define, such as the Doppler provider's `host`, from the objects that
# set them.
#
# Escape hatches: `extraArgs` and `env` for the controller;
# `webhookCheck.image`; `partsOverlays` on any part.
#
# `out`:
#   out.mkSecretStore scope { name; spec; }
#       Builds a SecretStore in the caller's namespace. Refuses a
#       `{ name; key; }` Secret selector anywhere in the spec whose name is a
#       literal string, so each credential comes from a secret dependency
#       (`(dep.out.keyRef "<key>").valueFrom.secretKeyRef`), which orders the
#       store after the Secret and checks the key.
#   out.mkClusterSecretStore scope { name; spec; }
#       Builds a ClusterSecretStore with the same refusal, and also refuses a
#       selector without `namespace`, which the controller would read from
#       each ExternalSecret's namespace.
#   out.mkExternalSecret scope { name; spec; }
#       Builds an ExternalSecret. Sets `spec.target.template.metadata` to `{ }`
#       unless the spec sets it: without a template the controller copies the
#       ExternalSecret's labels and annotations, Kix's identity annotation
#       included, onto the Secret it writes, and `kix gc --full-scan` lists that
#       Secret as a copy. Refuses `spec.target.manifest`
#       (generic targets), which the controller runs only with
#       `--unsafe-allow-generic-targets` and RBAC the package does not grant.
#       The result carries `out.secretRef { keys; type ? null; }`, a
#       `scope.mkSecretRef` for the target Secret that is ordered after the
#       ExternalSecret. It refuses creationPolicy None, and, when the keys the
#       Secret receives are known (no `dataFrom` or `templateFrom`), a key
#       the ExternalSecret does not write.
#   out.crds.<Kind>
#       For `scope.mkCR`: ClusterExternalSecret, PushSecret,
#       ClusterPushSecret, ClusterGenerator, and the generator kinds
#       (Password, UUID, Fake, VaultDynamicSecret, ...). There are no handles
#       for ExternalSecret, SecretStore, and ClusterSecretStore, which go
#       through the builders above, and none for GeneratorState, which the
#       controller manages.
#   out.version
#       The External Secrets Operator version `image.tag` names.
#
# Consumer pattern, in an instance that depends on `externalSecrets` and on
# a secret dependency `vaultToken` declaring key `token`:
#
#   store = externalSecrets.out.mkSecretStore scope {
#     name = "vault";
#     spec.provider.vault = {
#       server = "https://vault.example.com";
#       path = "secret";
#       version = "v2";
#       auth.tokenSecretRef = (vaultToken.out.keyRef "token").valueFrom.secretKeyRef;
#     };
#   };
#   sync = externalSecrets.out.mkExternalSecret scope {
#     name = "billing";
#     spec = {
#       secretStoreRef = { name = self.store.out.name; kind = "SecretStore"; };
#       refreshInterval = "1h";
#       data = [ { secretKey = "API_KEY"; remoteRef = { key = "billing"; property = "api-key"; }; } ];
#     };
#   };
#   credentials = self.sync.out.secretRef { keys = [ "API_KEY" ]; };
#
# kix/lib/tests/units/external-secrets.nix evaluates this pattern.
#
# root = the controller Deployment; the webhook check runs after it.

{
  scope,
  lib,
  kix,
  availability,
}:
let
  c = import ./common.nix { inherit lib kix scope; };
  inherit (c)
    name
    release
    ports
    crdSpecs
    kindOf
    pluralOf
    unexposedKinds
    crdOf
    labelsFor
    ;

  # Secret selectors (`{ name; key; namespace?; }`, the upstream
  # SecretKeySelector) in a store spec, with their paths. `literal` is true
  # when the name is a plain string; a name from a secret dependency's
  # `keyRef` or from `kix.untrackedRef` carries string context.
  secretSelectors =
    path: v:
    if builtins.isAttrs v then
      let
        isSelector =
          v ? name
          && v ? key
          && builtins.isString v.name
          && lib.all (
            n:
            builtins.elem n [
              "name"
              "key"
              "namespace"
            ]
          ) (builtins.attrNames v);
      in
      if isSelector then
        [
          {
            inherit path;
            inherit (v) name key;
            literal = !builtins.hasContext v.name;
            hasNamespace = v ? namespace;
          }
        ]
      else
        lib.concatLists (lib.mapAttrsToList (k: secretSelectors "${path}.${k}") v)
    else if builtins.isList v then
      lib.concatLists (lib.imap0 (i: secretSelectors "${path}[${toString i}]") v)
    else
      [ ];
in
{
  meta = {
    version = release;
    description = "External Secrets Operator, which syncs secrets from external stores into Kubernetes Secrets";
    owner = "platform";
    defaultAliases = [ "externalSecrets" ];
    # One instance per cluster; see the header.
    conflictsWith = [ "cluster:externalSecrets" ];
    # Upstream states the Kubernetes versions it supports for each release
    # in a table in docs/introduction/stability-support.md and tests no
    # others. The table does not say that other versions fail. The CRD rules
    # use only CEL functions that Kubernetes has had since 1.25, and the
    # manifests use only v1 APIs, so no hard range is set. Move `supported`
    # with `release`.
    k8s.supported = {
      minVersion = "1.37";
      maxVersion = "1.37";
      source = "the support table in External Secrets Operator's stability documentation";
    };
    network.intents = {
      # Provider APIs are runtime data in SecretStore specs. Cloud secret
      # managers serve HTTPS on 443.
      providers.egress = [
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
      # The API server calls the admission webhook. Only the webhook pods
      # listen on this port.
      webhook.ingress = [
        {
          from = "apiserver";
          ports = [
            {
              port = ports.webhook;
              protocol = "TCP";
            }
          ];
        }
      ];
    };
  };

  assertions =
    { config, ... }:
    let
      generic = builtins.filter (
        a:
        a == "--unsafe-allow-generic-targets"
        || (
          lib.hasPrefix "--unsafe-allow-generic-targets=" a && a != "--unsafe-allow-generic-targets=false"
        )
      ) config.extraArgs;
    in
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "the CRDs and RBAC in kix/packages/experimental/external-secrets are from ${release}";
      })
      {
        assertion = generic == [ ];
        message = "extraArgs sets ${lib.concatStringsSep ", " generic}, which lets ExternalSecrets write ConfigMaps and custom resources. The package grants the controller no RBAC for them and out.mkExternalSecret refuses spec.target.manifest. Remove the flag; create generic targets outside Kix.";
      }
    ];

  options = {
    image = kix.options.image {
      repository = "ghcr.io/external-secrets/external-secrets";
      tag = release;
      digest = "sha256:2400b8eb28f4e58ddfba772facbe46bb8cffd0dae3c8d66a75bfe8744d1c2069";
      description = "Image of the controller, the webhook, and the cert-controller. Its major.minor must match the vendored CRDs.";
    };

    # The controller caches the Secrets its ExternalSecrets manage, so its
    # memory grows with their number and size.
    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "64Mi";
      };
      limits = {
        cpu = "500m";
        memory = "512Mi";
      };
      description = "Resource requests and limits for the controller container. Raise `limits.memory` on a cluster with many ExternalSecrets. Each field keeps its default until set, and null removes a default.";
    };

    webhook.resources = kix.options.resources {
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

    certController.resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "32Mi";
      };
      limits = {
        cpu = "200m";
        memory = "256Mi";
      };
      description = "Resource requests and limits for the cert-controller container. Each field keeps its default until set, and null removes a default.";
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "--concurrent=4"
        "--loglevel=debug"
      ];
      description = "Flags appended to the controller's arguments. The package owns --enable-leader-election, --leader-election-id, --metrics-addr, --metrics-secure, --metrics-auth, and --live-addr, and refuses --unsafe-allow-generic-targets.";
    };

    env = kix.options.env;

    webhookCheck = kix.options.webhookCheck;

    metrics = kix.options.monitor;
  };

  build = [
    ./controller.nix
    ./webhook.nix

    (
      {
        self,
        config,
        controllerCredentials ? null,
        ...
      }:
      let
        # Builder errors go through this instance's `scope.fail` and name
        # the consumer's custom resource in the message.
        crName =
          consumerScope: kind: args:
          "${kind} ${consumerScope.namespaceName}/${args.name}";

        # Returns `result` once every Secret selector in the store's spec has
        # a tracked name and, when `needNamespace`, a namespace. A
        # ClusterSecretStore selector without one is read from each
        # ExternalSecret's namespace (referent authentication), which Kix
        # can neither order nor check.
        checkStoreSelectors =
          what: needNamespace: args: result:
          let
            selectors = secretSelectors "spec" (args.spec or { });
            literal = builtins.filter (sel: sel.literal) selectors;
            noNamespace = builtins.filter (sel: !sel.hasNamespace) selectors;
            first = builtins.head literal;
            firstNoNamespace = builtins.head noNamespace;
          in
          if literal != [ ] then
            scope.fail {
              message = "${what} names Secret \"${first.name}\" at ${first.path} by a literal string, so Kix neither orders the store after the Secret nor checks that it holds key \"${first.key}\".";
              fix = "Use (<secret dependency>.out.keyRef \"${first.key}\").valueFrom.secretKeyRef, or, for a Secret created outside Kix, name = kix.untrackedRef { name = \"${first.name}\"; kind = \"Secret\"; }.";
            }
          else if needNamespace && noNamespace != [ ] then
            scope.fail {
              message = "${what} names Secret \"${firstNoNamespace.name}\" at ${firstNoNamespace.path} without a namespace, so the controller reads it from the namespace of each ExternalSecret that uses the store, and Kix can neither order the store after it nor check its keys.";
              fix = "Add namespace = scope.namespaceName to the selector (the namespace of this instance's secret dependency).";
            }
          else
            result;

        identityCloud = (c.controllerCredentialsOf controllerCredentials).cloud;

        # Return the cloud a store calls with the controller's own
        # credentials, or null when it names its own credentials or
        # ServiceAccount. AWS and gcpsm stores do so without `auth`, and an
        # Azure store with `authType: WorkloadIdentity` and no
        # `serviceAccountRef`.
        ambientCloudOf =
          spec:
          let
            p = spec.provider or { };
          in
          if p ? aws && !(p.aws ? auth) then
            "aws"
          else if p ? gcpsm && !(p.gcpsm ? auth) then
            "gcp"
          else if
            p ? azurekv
            && (p.azurekv.authType or null) == "WorkloadIdentity"
            && !(p.azurekv ? serviceAccountRef)
          then
            "azure"
          else
            null;

        # Return `result` unless the store calls another cloud than the
        # controller's identity. The error goes through the consumer's
        # scope, so it names the instance that builds the store.
        checkAmbientCloud =
          consumerScope: args: result:
          let
            problem = kix.cloudIdentity.ambientProblem {
              cloud = ambientCloudOf (args.spec or { });
              holderName = "${scope.namespaceName}/${scope.instanceName}";
              inherit identityCloud;
            };
          in
          if problem == null then result else consumerScope.fail problem;

        # Refuses a generic target and sets empty template metadata when the
        # spec has none (see out.mkExternalSecret in the header).
        pinExternalSecret =
          consumerScope: args:
          let
            spec = args.spec or { };
            target = spec.target or { };
            what = crName consumerScope "ExternalSecret" args;
          in
          if target ? manifest then
            scope.fail {
              message = "${what} sets spec.target.manifest, a generic target. The controller writes one only with --unsafe-allow-generic-targets, and the package grants it no RBAC for ConfigMaps or custom resources.";
              fix = "Write a Secret target, or create this ExternalSecret outside Kix.";
            }
          else
            args
            // {
              spec = spec // {
                target = target // {
                  template = {
                    metadata = { };
                  }
                  // (target.template or { });
                };
              };
            };

        withSecretRef =
          consumerScope: what: args: cr:
          let
            inherit (args) spec;
            target = spec.target;
            template = target.template;
            policy = target.creationPolicy or "Owner";
            # A plain name: the reference requires the ExternalSecret below.
            secretName = target.name or args.name;
            dataKeys = map (d: d.secretKey) (spec.data or [ ]);
            templateKeys = builtins.attrNames (template.data or { });
            # The Secret's keys, or null when dataFrom or templateFrom adds
            # keys only the store knows, or when creationPolicy Merge keeps
            # the keys another writer put in the Secret. Template data replaces the synced
            # keys unless mergePolicy is Merge (ApplyTemplate in
            # pkg/controllers/externalsecret/externalsecret_controller_template.go).
            knownKeys =
              if policy == "Merge" || (spec.dataFrom or [ ]) != [ ] || (template.templateFrom or [ ]) != [ ] then
                null
              else if templateKeys == [ ] then
                dataKeys
              else
                templateKeys ++ lib.optionals ((template.mergePolicy or "Replace") == "Merge") dataKeys;
            secretRef =
              {
                keys,
                type ? null,
              }:
              let
                unknown = if knownKeys == null then [ ] else builtins.filter (k: !(builtins.elem k knownKeys)) keys;
              in
              if policy == "None" then
                scope.fail {
                  message = "out.secretRef of ${what} is not available, because creationPolicy None writes no Secret.";
                  fix = "Use another creationPolicy, or reference the Secret through its own dependency.";
                }
              else if unknown != [ ] then
                scope.fail {
                  message = "out.secretRef of ${what} declares ${lib.concatStringsSep ", " unknown}, which the ExternalSecret does not write. It writes ${lib.concatStringsSep ", " knownKeys}.";
                  fix = "Declare only those keys, or add the missing ones to spec.data or spec.target.template.data.";
                }
              else
                consumerScope.mkSecretRef {
                  name = secretName;
                  inherit keys;
                  type =
                    if type != null then
                      type
                    else if (template.type or "") != "" then
                      template.type
                    else
                      "Opaque";
                  requires = [ cr ];
                };
          in
          cr
          // {
            out = cr.out // {
              inherit secretRef;
            };
          };
      in
      {
        root = {
          resource = self.deployment;
          requires = lib.filter (r: r != null) (
            [
              self.serviceAccount
              self.controllerClusterRole
              self.controllerClusterRoleBinding
              self.leaderElectionRole
              self.leaderElectionRoleBinding
              self.certControllerClusterRole
              self.certControllerClusterRoleBinding
              self.certControllerRole
              self.certControllerRoleBinding
              self.webhookService
              self.webhookDeployment
              self.certControllerDeployment
              self.controllerMetricsService
              self.certControllerMetricsService
            ]
            ++ builtins.attrValues self.crds
          );
          postHooks = [ self.webhookCheck ];

          out = {
            version = kix.image.version config.image;

            # The cloud of the controller's identity, or null. A store that
            # names no credentials calls its cloud as this identity.
            inherit identityCloud;

            crds = builtins.listToAttrs (
              map (spec: lib.nameValuePair (kindOf spec) self.crds.${pluralOf spec}) (
                builtins.filter (spec: !(builtins.elem (kindOf spec) unexposedKinds)) crdSpecs
              )
            );

            mkSecretStore =
              consumerScope: args:
              checkStoreSelectors (crName consumerScope "SecretStore" args) false args (
                checkAmbientCloud consumerScope args ((crdOf self "SecretStore").out.mkCR consumerScope args)
              );

            mkClusterSecretStore =
              consumerScope: args:
              checkStoreSelectors "ClusterSecretStore ${args.name}" true args (
                checkAmbientCloud consumerScope args ((crdOf self "ClusterSecretStore").out.mkCR consumerScope args)
              );

            mkExternalSecret =
              consumerScope: args:
              let
                pinned = pinExternalSecret consumerScope args;
              in
              withSecretRef consumerScope (crName consumerScope "ExternalSecret" args) pinned (
                (crdOf self "ExternalSecret").out.mkCR consumerScope pinned
              );
          };
        };
      }
    )

    (kix.webhookCheck {
      labels = labelsFor "webhook-check";
      # One object for each webhook configuration, since the cert-controller
      # injects the CA into each separately.
      objects =
        { self, ... }:
        [
          {
            crd = crdOf self "ExternalSecret";
            spec = {
              secretStoreRef = {
                name = "${name}-webhook-check";
                kind = "SecretStore";
              };
              data = [
                {
                  secretKey = "check";
                  remoteRef.key = "check";
                }
              ];
            };
          }
          {
            crd = crdOf self "SecretStore";
            # The fake provider needs no credentials; its webhook validation
            # requires a non-empty key and value in each entry.
            spec.provider.fake.data = [
              {
                key = "check";
                value = "check";
              }
            ];
          }
        ];
      rerunOn =
        { self, ... }:
        {
          webhook-deployment = self.webhookDeployment;
          webhook-service = self.webhookService;
          cert-controller = self.certControllerDeployment;
          secretstore-webhook = self.secretStoreWebhook;
          externalsecret-webhook = self.externalSecretWebhook;
        };
    })

    # DI passes a build function only the arguments its formals name, so
    # each wrapper names every argument kix.monitor reads. The controller
    # scrape renames each series' own `namespace` label (the namespace of
    # the ExternalSecret or SecretStore) to `exported_namespace`, because
    # the target's `namespace` wins.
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
        sel = ''namespace="${c.ns}",service="${c.name}-metrics"'';
        operator = "External Secrets ${c.ns}/${c.name}";
      in
      kix.monitor {
        service = "controllerMetricsService";
        monitorPart = "controllerMonitor";
        rulesPart = "controllerAlerts";
        alerts = {
          ExternalSecretsControllerDown = {
            expr = kix.targetDownExpr { selector = sel; };
            "for" = "10m";
            severity = "warning";
            summary = "The External Secrets controller is down.";
            description = "No replica of the controller of ${operator} has answered a scrape for 10 minutes. Secrets it already wrote stay in place, but no ExternalSecret is refreshed, so a credential changed in the store does not reach the cluster. Check the Deployment ${c.name} in ${c.ns}.";
          };
          ExternalSecretNotReady = {
            expr = ''max by (namespace, service, exported_namespace, name) (externalsecret_status_condition{${sel},condition="Ready",status="False"}) == 1'';
            "for" = "15m";
            severity = "warning";
            summary = "An ExternalSecret fails to sync.";
            description = "ExternalSecret {{ $labels.exported_namespace }}/{{ $labels.name }} has not been Ready for 15 minutes, so the controller of ${operator} could not write its target Secret, which is missing or out of date. Its Ready condition names the error; check kubectl describe externalsecret {{ $labels.name }} -n {{ $labels.exported_namespace }}, and whether its store is Ready.";
          };
          ExternalSecretsSecretStoreNotReady = {
            expr = ''max by (namespace, service, exported_namespace, name) (secretstore_status_condition{${sel},condition="Ready",status="False"}) == 1'';
            "for" = "15m";
            severity = "warning";
            summary = "A SecretStore cannot reach its provider.";
            description = "SecretStore {{ $labels.exported_namespace }}/{{ $labels.name }} has not been Ready for 15 minutes, so the controller of ${operator} cannot sync the ExternalSecrets that use it. The provider refused the store's credentials or did not answer. Its Ready condition names the error; check kubectl describe secretstore {{ $labels.name }} -n {{ $labels.exported_namespace }}.";
          };
          ExternalSecretsClusterSecretStoreNotReady = {
            expr = ''max by (namespace, service, name) (clustersecretstore_status_condition{${sel},condition="Ready",status="False"}) == 1'';
            "for" = "15m";
            severity = "warning";
            summary = "A ClusterSecretStore cannot reach its provider.";
            description = "ClusterSecretStore {{ $labels.name }} has not been Ready for 15 minutes, so the controller of ${operator} cannot sync the ExternalSecrets that use it. The provider refused the store's credentials or did not answer. Its Ready condition names the error; check kubectl describe clustersecretstore {{ $labels.name }}.";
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
      let
        sel = ''namespace="${c.ns}",service="${c.webhookServiceName}"'';
      in
      kix.monitor {
        name = "${scope.instanceName}-webhook";
        service = "webhookService";
        monitorPart = "webhookMonitor";
        rulesPart = "webhookAlerts";
        alerts.ExternalSecretsWebhookDown = {
          expr = kix.targetDownExpr { selector = sel; };
          "for" = "10m";
          severity = "warning";
          summary = "The External Secrets webhook is down.";
          description = "No replica of the admission webhook of External Secrets ${c.ns}/${c.name} has answered a scrape for 10 minutes. Its webhook configurations fail closed, so the API server refuses every create and update of an ExternalSecret, SecretStore, or ClusterSecretStore, and deploys that write one fail. Check the Deployment ${c.name}-webhook in ${c.ns}.";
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
      let
        sel = ''namespace="${c.ns}",service="${c.name}-cert-controller-metrics"'';
      in
      kix.monitor {
        name = "${scope.instanceName}-cert-controller";
        service = "certControllerMetricsService";
        monitorPart = "certControllerMonitor";
        rulesPart = "certControllerAlerts";
        alerts.ExternalSecretsCertControllerDown = {
          expr = kix.targetDownExpr { selector = sel; };
          "for" = "10m";
          severity = "warning";
          summary = "The External Secrets cert-controller is down.";
          description = "No replica of the cert-controller of External Secrets ${c.ns}/${c.name} has answered a scrape for 10 minutes. The webhook keeps serving with its current certificate, but nothing renews it or writes the CA back into a webhook configuration that lost it, and the API server then refuses ExternalSecret and SecretStore writes. Check the Deployment ${c.name}-cert-controller in ${c.ns}.";
        };
      } args
    )
  ];
}
