# The Deployment, ServiceAccount, and metrics Service of each controller, the
# Services Flux's controllers and webhooks use, and the network policy between
# the controllers.

{
  self,
  config,
  clusterConfig,
  scope,
  lib,
  kix,
  availability,
  prometheus ? null,
  priorityClass ? null,
  sourceControllerIdentity ? null,
  kustomizeControllerIdentity ? null,
  helmControllerIdentity ? null,
  notificationControllerIdentity ? null,
  imageReflectorControllerIdentity ? null,
  imageAutomationControllerIdentity ? null,
  ...
}:
let
  inherit (import ./release.nix) controllers;
  ports = {
    # Artifacts on source-controller and source-watcher, events on
    # notification-controller.
    http = 9090;
    webhook = 9292;
    metrics = 8080;
    health = 9440;
  };

  identities = {
    sourceController = sourceControllerIdentity;
    kustomizeController = kustomizeControllerIdentity;
    helmController = helmControllerIdentity;
    notificationController = notificationControllerIdentity;
    imageReflectorController = imageReflectorControllerIdentity;
    imageAutomationController = imageAutomationControllerIdentity;
  };

  enabled = lib.filterAttrs (key: _: config.${key}.enabled or true) controllers;
  isOn = key: enabled ? ${key};
  hasMetrics = config.metrics.enabled && prometheus != null;
  tenants = config.multiTenancy.enabled;

  # The identity of `key`'s ServiceAccount. Objects that name no ServiceAccount
  # of their own log in to the cloud with it, also those of a tenant.
  identityOf =
    key:
    let
      dep = identities.${key} or null;
    in
    if tenants && dep != null then
      scope.fail {
        message = "multiTenancy.enabled is true and deps.${key}Identity gives ${controllers.${key}.name} a cloud role. Every tenant's Flux objects could use that role.";
        fix = "Remove deps.${key}Identity, and give the Flux objects a ServiceAccount of their own with a cloud role. Or set multiTenancy.enabled = false.";
        dependency = "${key}Identity";
      }
    else
      dep;

  # The fileserver's own address. It is a literal, because the Service selects
  # the pods that would read it.
  ownAddress = c: "${c.name}.${scope.namespaceName}.svc.${clusterConfig.clusterDomain}.";

  # Flux's multi-tenancy lockdown, as its installation guide lists the flags.
  tenantFlags =
    key:
    lib.optional (key != "sourceController") "--no-cross-namespace-refs=true"
    ++ lib.optional (key == "kustomizeController") "--no-remote-bases=true"
    ++ lib.optional (builtins.elem key [
      "kustomizeController"
      "helmController"
      "sourceWatcher"
    ]) "--default-service-account=${config.multiTenancy.defaultServiceAccount}";

  # The controllers parse their flags with pflag (main.go in each repository).
  argsOf =
    key: c:
    kix.mergeArgs {
      inherit scope;
      option = "${key}.extraArgs";
      parser = "gnu";
      args = [
        {
          defaults = [
            "--watch-all-namespaces=true"
            "--log-level=info"
            "--log-encoding=json"
          ];
        }
        {
          flags = [ "--enable-leader-election=true" ];
          reason = "leader election keeps one pod active during an update and when a standby runs.";
        }
        {
          flags =
            if key == "notificationController" then
              [ "--events-addr=:${toString ports.http}" ]
            else
              [ "--events-addr=http://${self.notificationService.out.fqdn}./" ];
          reason = "the controllers send their events to Service ${controllers.notificationController.name}.";
        }
        {
          names = [
            "--metrics-addr"
            "--health-addr"
            "--receiverAddr"
            "--storage-addr"
          ];
          reason = "the probes and the Services use the default ports.";
        }
      ]
      # source-watcher's artifacts are behind this gate in both controllers
      # (internal/features). A `--feature-gates` in extraArgs adds to it.
      ++ lib.optional (
        isOn "sourceWatcher"
        && builtins.elem key [
          "kustomizeController"
          "helmController"
        ]
      ) "--feature-gates=ExternalArtifact=true"
      ++ lib.optional tenants {
        flags = tenantFlags key;
        from = "multiTenancy.enabled";
      }
      ++ lib.optional (hasData c) {
        flags = [ "--storage-path=/data" ];
        reason = "the volume for its files is mounted there.";
      }
      ++ lib.optional (c.artifacts or false) {
        flags = [ "--storage-adv-addr=${ownAddress c}" ];
        reason = "the other controllers fetch artifacts from Service ${c.name}.";
      };
    } config.${key}.extraArgs;

  envOf =
    key:
    kix.mkEnvVars (
      kix.mergeEnv {
        inherit scope;
        option = "${key}.env";
        defaults = lib.optionalAttrs (key == "sourceController") {
          # The root filesystem is read-only.
          TUF_ROOT = "/tmp/.sigstore";
        };
        owned = [
          {
            vars.RUNTIME_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace";
            from = "the instance's namespace";
          }
          {
            # source-controller reads them where a flag is not set (main.go).
            names = [
              "METRICS_ADDR"
              "EVENTS_ADDR"
            ];
            reason = "the Services use the default ports.";
          }
        ];
      } config.${key}.env
    )
    ++
      lib.optional ((config.${key}.resources.limits or { }) ? memory && !(config.${key}.env ? GOMEMLIMIT))
        {
          name = "GOMEMLIMIT";
          valueFrom.resourceFieldRef = {
            resource = "limits.memory";
            divisor = "1";
          };
        };

  # Only `app`, as Flux's own manifests and the Helm chart have it. A
  # Deployment's selector cannot change, so this lets Kix take over either.
  selectorOf = c: { app = c.name; };
  labelsOf = c: {
    "app.kubernetes.io/part-of" = "flux";
    "app.kubernetes.io/component" = c.name;
  };

  # One `component` for each Service, so that a label selector finds only one.
  serviceLabels = name: labelsOf { inherit name; };

  hasData = c: c.artifacts or false || c.data or false;

  deploymentOf =
    key: c:
    scope.mkDeployment (
      {
        inherit (c) name;
        labels = labelsOf c;
        requires = builtins.attrValues self.crds ++ [
          self.controllerRoleBinding
          self.reconcilerRoleBinding
        ];
        spec = {
          selector.matchLabels = selectorOf c;
          replicas =
            if c ? singleReplica then
              1
            else
              # A standby takes over when the leader is lost. Both pods of
              # notification-controller take events and webhooks.
              kix.availability.pick availability {
                none = 1;
                pod = 1;
                node = 2;
                zone = 2;
              };
          template = {
            metadata.labels = scope.selectorLabels // labelsOf c // selectorOf c;
            spec = {
              serviceAccount = self."${key}ServiceAccount";
              priorityClassName = if priorityClass != null then priorityClass.out.name else null;
              terminationGracePeriodSeconds = c.grace;
              securityContext = {
                runAsNonRoot = true;
                # The images' user (Dockerfile in each repository).
                runAsUser = 65534;
                runAsGroup = 65534;
                fsGroup = 1337;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  name = "manager";
                  image = kix.image.ref config.${key}.image;
                  imagePullPolicy = config.${key}.image.pullPolicy;
                  args = argsOf key c;
                  env = envOf key;
                  ports =
                    lib.optional (c.artifacts or false || key == "notificationController") (kix.port "http" ports.http)
                    ++ lib.optional (key == "notificationController") (kix.port "http-webhook" ports.webhook)
                    ++ [
                      (kix.port "http-prom" ports.metrics)
                      (kix.port "healthz" ports.health)
                    ];
                  livenessProbe.httpGet = {
                    path = "/healthz";
                    port = "healthz";
                  };
                  readinessProbe.httpGet = {
                    path = "/readyz";
                    port = "healthz";
                  };
                  inherit (config.${key}) resources;
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    readOnlyRootFilesystem = true;
                    capabilities.drop = [ "ALL" ];
                  };
                  volumeMounts = [
                    {
                      name = "tmp";
                      mountPath = "/tmp";
                    }
                  ]
                  ++ lib.optional (hasData c) {
                    name = "data";
                    mountPath = "/data";
                  };
                }
              ];
              volumes = [
                {
                  name = "tmp";
                  emptyDir = { };
                }
              ]
              ++ lib.optional (hasData c) {
                name = "data";
                emptyDir = { };
              };
            };
          };
        }
        // lib.optionalAttrs (c ? singleReplica) { strategy.type = "Recreate"; };
      }
      // lib.optionalAttrs (c ? singleReplica) {
        availability = {
          max = "none";
          reason = c.singleReplica;
        };
      }
    );

  httpService =
    key: name: targetPort:
    self.${key}
    |> kix.service.fromWorkload {
      inherit name;
      labels = serviceLabels name;
      # 443 as in Flux's manifests. The controllers use it when they check
      # each other's SPIFFE certificates.
      ports = [
        {
          name = "http";
          port = 80;
          inherit targetPort;
          protocol = "TCP";
        }
        {
          name = "https";
          port = 443;
          inherit targetPort;
          protocol = "TCP";
        }
      ];
    }
    |> scope.mkResource;

  inherit (scope.networkPolicyEnforcer) netpol;
  servers = builtins.filter (c: c.artifacts or false) (builtins.attrValues enabled);
  httpPort = [
    {
      port = ports.http;
      protocol = "TCP";
    }
  ];
in
enabled
|> lib.concatMapAttrs (
  key: c: {
    ${key} = deploymentOf key c;

    "${key}ServiceAccount" =
      let
        credentials = kix.cloudIdentity.useIdentity {
          inherit scope;
          dep = identityOf key;
          arg = "${key}Identity";
          secretGoesTo = "the Secret that the Flux object names, such as `spec.secretRef`";
        };
      in
      {
        apiVersion = "v1";
        kind = "ServiceAccount";
        inherit (c) name;
        labels = labelsOf c;
      }
      |> credentials.bind
      |> scope.mkResource;

    "${key}MetricsService" =
      if hasMetrics then
        self.${key}
        |> kix.service.fromWorkload {
          name = "${c.name}-metrics";
          labels = serviceLabels "${c.name}-metrics";
          ports = [
            {
              name = "metrics";
              port = ports.metrics;
              targetPort = "http-prom";
              protocol = "TCP";
            }
          ];
        }
        |> scope.mkResource
      else
        null;
  }
)
|> (
  parts:
  parts
  // {
    sourceService = httpService "sourceController" controllers.sourceController.name "http";
    notificationService =
      httpService "notificationController" controllers.notificationController.name
        "http";
    # Git hosts and registries call the webhooks of Receiver objects here.
    service = httpService "notificationController" "webhook-receiver" "http-webhook";
    watcherService =
      if isOn "sourceWatcher" then
        httpService "sourceWatcher" controllers.sourceWatcher.name "http"
      else
        null;

    # The controllers read an artifact's address from the status of the source
    # object, so no reference in the build shows this traffic.
    artifactPolicy = kix.operandPolicy {
      inherit scope;
      name = "${scope.instanceName}-artifacts";
      operandOf = null;
      selector = scope.selectorLabels;
      egress = map (
        c:
        netpol.mkServiceEgressRule {
          selector = selectorOf c;
          namespace = scope.namespaceName;
          sourceNamespace = scope.namespaceName;
          ports = httpPort;
        }
      ) servers;
      ingress = [
        (netpol.mkCallerIngressRule {
          callerSelector = scope.selectorLabels;
          callerNamespace = scope.namespaceName;
          ports = httpPort;
        })
      ];
    };
  }
)
