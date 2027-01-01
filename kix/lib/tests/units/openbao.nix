# Tests for kix/packages/experimental/openbao: the self-initialization config and the
# reconcile Job's role and policy, the Raft join addresses, the shamir mode,
# the package's refusals, `out.externalSecretsProvider` with its
# refusals, and the metrics listener, ServiceMonitor, and alert rules that a
# prometheus dependency turns on. OpenBao runs as instance `openbao` in
# namespace `secrets`, and the store's consumer in `app`.

{
  lib,
  kixKeys,
  kixlib,
  eval,
  mkCluster,
  manifests,
  dataVersionsOf,
  ofKind,
  byName,
  evalFails,
  multiZone,
  netpolOn,
  alertRulesOf,
  allSelect,
  prometheusStub,
  singleNode,
  ...
}:

let
  openbaoPackage = import ../../../packages/experimental/openbao;
  certManagerPackage = import ../../../packages/experimental/cert-manager;
  externalSecretsPackage = import ../../../packages/experimental/external-secrets;
  secretPackage = import ../../../packages/stable/secret;

  # The instance config of the test cluster: one engine, one policy, and a
  # role bound to the consumer's ServiceAccount.
  declared = {
    secretsEngines = {
      secret = {
        type = "kv";
        options.version = "2";
      };
      pki.type = "pki";
    };
    policies.app-read = ''path "secret/data/app/*" { capabilities = ["read"] }'';
    kubernetesAuth.roles.app = {
      bound_service_account_names = [ "store" ];
      bound_service_account_namespaces = [ "app" ];
      token_policies = [ "app-read" ];
    };
  };

  # A ClusterSecretStore from `out.externalSecretsProvider` with `args`
  # over the arguments that match `declared`.
  mkConsumer = args: {
    meta = {
      description = "OpenBao store consumer";
      owner = "test";
    };
    build =
      {
        self,
        scope,
        externalSecrets,
        openbao,
        ...
      }:
      {
        sa = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          name = args.saName or "store";
        };
        store = externalSecrets.out.mkClusterSecretStore scope {
          name = "openbao";
          spec = {
            provider = openbao.out.externalSecretsProvider scope (
              {
                serviceAccount = self.sa;
                role = "app";
                mount = "secret";
              }
              // removeAttrs args [ "saName" ]
            );
            conditions = [ { namespaces = [ scope.namespaceName ]; } ];
          };
        };
        root = self.store;
      };
  };

  clusterWith =
    {
      config ? declared,
      consumer ? null,
      consumerNamespace ? "app",
      unsealKey ? true,
      modules ? [ ],
    }:
    mkCluster (
      [
        {
          instances.cert-manager.cert-manager.package = certManagerPackage;
          instances.secrets = {
            openbao = {
              package = openbaoPackage;
              inherit config;
            };
          }
          // lib.optionalAttrs unsealKey {
            openbao-unseal = {
              package = secretPackage;
              aliases = [ "unsealKey" ];
              config.stringData.key = "0123456789abcdef0123456789abcdef";
            };
          };
        }
      ]
      ++ lib.optional (consumer != null) (
        { ref, ... }:
        {
          instances.external-secrets.external-secrets.package = externalSecretsPackage;
          instances.${consumerNamespace}.consumer = {
            package = consumer;
            deps.openbao = ref.secrets.openbao;
          };
        }
      )
      ++ modules
    );

  find =
    cluster: kind: name:
    byName name (ofKind kind (manifests cluster));

  cluster = clusterWith { consumer = mkConsumer { }; };
  netpolCluster = clusterWith {
    consumer = mkConsumer { };
    modules = [ netpolOn ];
  };
  cnps = ofKind "CiliumNetworkPolicy" (manifests netpolCluster);
  cnpIn =
    ns: name:
    lib.findFirst (m: m.metadata.name == name && (m.metadata.namespace or null) == ns) null cnps;
  zoneCluster = clusterWith { modules = [ multiZone ]; };
  withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
  monitoredCluster = clusterWith { modules = [ withPrometheus ]; };

  # A bucket outside the cluster, as the instance's `backupBucket`.
  withBackup = backupTo { };
  backupTo =
    extra:
    { ref, ... }:
    {
      instances.secrets = {
        openbao.deps.backupBucket = ref.secrets.snapshots;
        snapshots.package = eval.mkImport {
          scope = "namespace";
          out = {
            url = "https://s3.example.net";
            bucket = "snapshots";
            region = "eu-example-1";
            pathStyle = true;
            credentials = ref.secrets.snapshots-key;
          }
          // extra;
        };
        snapshots-key = {
          package = secretPackage;
          config.stringData = {
            accessKeyId = "test";
            secretAccessKey = "test";
          };
        };
      };
    };
  backupCluster = clusterWith {
    modules = [
      withBackup
      netpolOn
    ];
  };

  # The key before `unsealKey`, as the instance's `previousUnsealKey`.
  withPreviousKey =
    { ref, ... }:
    {
      instances.secrets = {
        openbao.deps.previousUnsealKey = ref.secrets.old-unseal;
        old-unseal = {
          package = secretPackage;
          config.stringData.key = "fedcba9876543210fedcba9876543210";
        };
      };
    };

  initOf = c: builtins.fromJSON (find c "ConfigMap" "openbao-init").data."init.json";
  bootstrapRequests =
    c: lib.foldl' (acc: r: acc // r) { } (builtins.head (initOf c).initialize).kix-bootstrap.request;
  serverConfigOf = c: builtins.fromJSON (find c "ConfigMap" "openbao-config").data."server.json";
  containerOf = c: builtins.head (find c "StatefulSet" "openbao").spec.template.spec.containers;
  pathsOf =
    policy:
    map builtins.head (
      builtins.filter (m: m != null) (
        map (builtins.match ''path "([^"]+)".*'') (lib.splitString "\n" policy)
      )
    );
  hashOf =
    nsName: inst: part:
    builtins.unsafeDiscardStringContext
      cluster.instances.${nsName}.${inst}.raw.${part}.out.identityHash;
  dependsOn = m: lib.splitString "," (m.metadata.annotations.${kixKeys.dependsOn} or "");

  # The package's assertions read only `config` and `lib`.
  assertionsOf =
    (openbaoPackage {
      inherit lib;
      scope = {
        instanceName = "openbao";
        namespaceName = "secrets";
      };
      kix = kixlib;
      availability = "none";
    }).assertions;
  defaultConfig = {
    image.tag = "2.7.1";
    seal = {
      type = "static";
      keyId = "1";
      previousKeyId = null;
    };
    policies = { };
    kubernetesAuth.roles = { };
    secretsEngines = { };
  };
  failedWith =
    over:
    map (a: a.message) (
      builtins.filter (a: !a.assertion) (assertionsOf {
        config = lib.recursiveUpdate defaultConfig over;
      })
    );
  role = policies: {
    bound_service_account_names = [ "a" ];
    bound_service_account_namespaces = [ "b" ];
    token_policies = policies;
  };
  refusedOnlyBy =
    over: needle:
    let
      failed = failedWith over;
    in
    failedWith { } == [ ] && builtins.length failed == 1 && lib.hasInfix needle (builtins.head failed)
    || throw "openbao assertions for ${builtins.toJSON over}: ${builtins.toJSON failed}";
in
{
  # The role self-initialization creates for the reconcile Job binds that
  # Job's ServiceAccount in OpenBao's namespace and nothing else.
  openbao-reconcile-role-binds-only-job-sa =
    let
      data = (bootstrapRequests cluster).reconcile-role.data;
      jobSa = (find cluster "Job" "openbao-reconcile").spec.template.spec.serviceAccountName;
    in
    (
      data.bound_service_account_names == [ jobSa ]
      && data.bound_service_account_namespaces == [ "secrets" ]
      && data.token_policies == [ "kix-reconcile" ]
      && jobSa == "openbao-reconcile"
    )
    || throw "openbao reconcile role: ${builtins.toJSON data}, Job SA ${jobSa}";

  # The reconcile policy grants the policy and role paths, one mount path per
  # declared engine, and the recovery key's first making, in self-initialization and in the Job's ConfigMap.
  openbao-reconcile-policy-paths =
    let
      expected = [
        "sys/policies/acl/*"
        "auth/kubernetes/role/*"
        "sys/mounts/pki"
        "sys/mounts/secret"
        "sys/rotate/recovery/init"
      ];
      init = pathsOf (bootstrapRequests cluster).reconcile-policy.data.policy;
      job = pathsOf (find cluster "ConfigMap" "openbao-reconcile").data."reconcile.hcl";
    in
    (init == expected && job == expected)
    || throw "openbao reconcile policy paths: init ${builtins.toJSON init}, job ${builtins.toJSON job}";

  # Self-initialization enables Kubernetes auth before configuring it, and
  # writes the policy before the role that names it.
  openbao-self-init-order =
    let
      names =
        map (r: builtins.head (builtins.attrNames r))
          (builtins.head (initOf cluster).initialize).kix-bootstrap.request;
    in
    names == [
      "enable-kubernetes-auth"
      "configure-kubernetes-auth"
      "reconcile-policy"
      "reconcile-role"
    ]
    || throw "openbao self-init order: ${builtins.toJSON names}";

  # At level zone, three pods: every pod is a retry_join target.
  openbao-retry-join-per-pod =
    let
      joins = map (j: j.leader_api_addr) (serverConfigOf zoneCluster).storage.raft.retry_join;
      podUrl = i: "https://openbao-${toString i}.openbao-headless.secrets.svc.cluster.local:8200";
    in
    (
      (find zoneCluster "StatefulSet" "openbao").spec.replicas == 3
      &&
        joins == map podUrl [
          0
          1
          2
        ]
    )
    || throw "openbao retry_join: ${builtins.toJSON joins}";

  # With three pods, pod 0 asks for the claim the StatefulSet makes for pod 1,
  # and may read that claim only. A single pod has no peer and no permission.
  openbao-pod-zero-asks-for-the-peer-claim =
    let
      asked =
        c: (lib.findFirst (e: e.name == "PEER_CLAIM") { value = null; } (containerOf c).env).value or null;
      single = clusterWith { modules = [ { cluster.availability.default = "none"; } ]; };
      ss = find zoneCluster "StatefulSet" "openbao";
      claim = "${(builtins.head ss.spec.volumeClaimTemplates).metadata.name}-${ss.metadata.name}-1";
      role = find zoneCluster "Role" "openbao-peer-claim";
      binding = find zoneCluster "RoleBinding" "openbao-peer-claim";
    in
    (
      asked zoneCluster == claim
      &&
        role.rules == [
          {
            apiGroups = [ "" ];
            resources = [ "persistentvolumeclaims" ];
            resourceNames = [ claim ];
            verbs = [ "get" ];
          }
        ]
      && map (x: x.name) binding.subjects == [ ss.spec.template.spec.serviceAccountName ]
      && asked single == ""
      && builtins.all (r: r.metadata.name != "openbao-peer-claim") (ofKind "Role" (manifests single))
    )
    || throw "openbao peer claim: three pods ask for ${builtins.toJSON (asked zoneCluster)}, one pod for ${builtins.toJSON (asked single)}, rules ${builtins.toJSON role.rules}";

  # Kubernetes expands $(POD_NAME) only in variables listed after it.
  openbao-pod-name-env-first =
    (builtins.head (containerOf cluster).env).name == "POD_NAME"
    || throw "openbao env order: ${builtins.toJSON (map (e: e.name) (containerOf cluster).env)}";

  # The store from the provider reads the CA from OpenBao's namespace, logs
  # in as the consumer's ServiceAccount, and is ordered after the reconcile
  # Job that writes the role and after the Certificate that writes the CA
  # Secret. It expects no Secret by name: the deploy would look for it in
  # the store's own namespace, and a ClusterSecretStore has none.
  openbao-external-secrets-provider =
    let
      store = find cluster "ClusterSecretStore" "openbao";
      vault = store.spec.provider.vault;
      job = hashOf "secrets" "openbao" "reconcile";
      certificate = hashOf "secrets" "openbao" "serverCertificate";
    in
    (
      vault.server == "https://openbao.secrets.svc.cluster.local:8200"
      && vault.path == "secret"
      && vault.version == "v2"
      &&
        vault.caProvider == {
          type = "Secret";
          name = "openbao-tls";
          key = "ca.crt";
          namespace = "secrets";
        }
      &&
        vault.auth.kubernetes == {
          mountPath = "kubernetes";
          role = "app";
          serviceAccountRef = {
            name = "store";
            namespace = "app";
          };
        }
      && lib.any (lib.hasInfix job) (dependsOn store)
      && lib.any (lib.hasInfix certificate) (dependsOn store)
      && !((store.metadata.annotations or { }) ? ${kixKeys.expects})
    )
    || throw "openbao provider: ${builtins.toJSON store}";

  # The store's address opens the external-secrets controller's egress to
  # OpenBao on 8200 in the controller's namespace, and OpenBao's ingress
  # from the controller's namespace.
  openbao-external-secrets-network-edge =
    let
      egress = cnpIn "external-secrets" "app-consumer-clustersecretstore-openbao-egress";
      ingress = cnpIn "secrets" "app-consumer-clustersecretstore-openbao-to-openbao-ingress";
      json = builtins.toJSON { inherit egress ingress; };
    in
    (
      egress != null
      && ingress != null
      && egress.spec.endpointSelector.matchLabels."app.kubernetes.io/component" == "controller"
      && lib.any (
        r: (r.namespace or null) == "secrets" && map (p: p.port) (r.ports or [ ]) == [ 8200 ]
      ) egress.spec.egress
      && lib.any (
        r:
        (r.callerNamespace or null) == "external-secrets"
        && (r.callerSelector."app.kubernetes.io/component" or null) == "controller"
        && map (p: p.port) (r.ports or [ ]) == [ 8200 ]
      ) ingress.spec.ingress
    )
    || throw "openbao network edge: ${json}; policies: ${
      builtins.toJSON (map (m: "${m.metadata.namespace or ""}/${m.metadata.name}") cnps)
    }";

  # Each refusal of the provider, beside the positive control above.
  openbao-provider-refuses-unknown-role =
    evalFails (clusterWith {
      consumer = mkConsumer { role = "other"; };
    })
    && !(evalFails cluster);
  openbao-provider-refuses-unbound-sa =
    evalFails (clusterWith {
      consumer = mkConsumer { saName = "other"; };
    })
    && !(evalFails cluster);
  openbao-provider-refuses-unbound-namespace =
    evalFails (clusterWith {
      consumer = mkConsumer { };
      consumerNamespace = "elsewhere";
    })
    && !(evalFails cluster);
  openbao-provider-refuses-non-kv-mount =
    evalFails (clusterWith {
      consumer = mkConsumer { mount = "pki"; };
    })
    && evalFails (clusterWith {
      consumer = mkConsumer { mount = "missing"; };
    })
    && !(evalFails cluster);
  # `*` binds any ServiceAccount and namespace.
  openbao-provider-wildcard-binds =
    !(evalFails (clusterWith {
      config = lib.recursiveUpdate declared {
        kubernetesAuth.roles.app = {
          bound_service_account_names = [ "*" ];
          bound_service_account_namespaces = [ "*" ];
        };
      };
      consumer = mkConsumer { saName = "other"; };
      consumerNamespace = "elsewhere";
    }));

  # Shamir: no self-initialization, no static seal, no reconcile Job.
  openbao-shamir-renders-no-init =
    let
      c = clusterWith {
        config.seal.type = "shamir";
        unsealKey = false;
      };
      ms = manifests c;
    in
    (
      byName "openbao-reconcile" (ofKind "Job" ms) == null
      && byName "openbao-init" (ofKind "ConfigMap" ms) == null
      && !((serverConfigOf c) ? seal)
      && find c "StatefulSet" "openbao" != null
    )
    || throw "openbao shamir: ${builtins.toJSON (serverConfigOf c)}";
  # Declared policies, roles, or engines need the Job, which shamir has none
  # of.
  openbao-shamir-refuses-declarations =
    evalFails (clusterWith {
      config = declared // {
        seal.type = "shamir";
      };
      unsealKey = false;
    })
    && refusedOnlyBy {
      seal.type = "shamir";
      policies.p = "";
    } "self-initialization needs the static seal";

  # The static seal needs the key.
  openbao-static-needs-unseal-key =
    evalFails (clusterWith {
      unsealKey = false;
    })
    && !(evalFails cluster);

  # Reserved and invalid names, and roles naming undeclared policies.
  openbao-refuses-reserved-policy =
    refusedOnlyBy { policies.kix-reconcile = ""; } "the package writes the other two"
    && refusedOnlyBy { policies.root = ""; } "OpenBao owns root";
  openbao-refuses-reserved-role = refusedOnlyBy {
    kubernetesAuth.roles.kix-reconcile = role [ ];
  } "which the package writes for its own Jobs";
  openbao-refuses-invalid-names =
    refusedOnlyBy { policies."a b" = ""; } "policies has the names"
    && refusedOnlyBy { kubernetesAuth.roles."-x" = role [ ]; } "kubernetesAuth.roles has the names";
  openbao-refuses-unknown-token-policy =
    refusedOnlyBy { kubernetesAuth.roles.r = role [ "missing" ]; } "r -> missing"
    && failedWith { kubernetesAuth.roles.r = role [ "default" ]; } == [ ];
  openbao-refuses-bad-engine-path =
    refusedOnlyBy { secretsEngines."sys/x".type = "kv"; } "secretsEngines has the paths"
    && refusedOnlyBy { secretsEngines."/x".type = "kv"; } "secretsEngines has the paths"
    && failedWith { secretsEngines."team/kv".type = "kv"; } == [ ];

  # The listener option tls_auto_reload needs 2.7; a tag that is not a
  # version is not checked.
  openbao-refuses-old-image =
    refusedOnlyBy { image.tag = "2.6.4"; } "older than OpenBao 2.7"
    && failedWith { image.tag = "2.10.0"; } == [ ]
    && failedWith { image.tag = "custom-build"; } == [ ];

  # `settings` cannot replace a key the package sets, and `env` cannot set
  # an owned variable.
  openbao-settings-locked =
    evalFails (clusterWith {
      config = declared // {
        settings.seal = { };
      };
    })
    && !(evalFails (clusterWith {
      config = declared // {
        settings.log_level = "debug";
      };
    }));
  # The audit log is on by default. Devices in `settings`
  # are added to it, and without any the key is absent: OpenBao does not
  # start with an empty list.
  openbao-audit-log =
    let
      auditOf =
        config:
        (serverConfigOf (clusterWith {
          config = declared // config;
        })).audit or null;
      file = name: description: file_path: {
        file.${name} = {
          inherit description;
          options = { inherit file_path; };
        };
      };
      own = file "kix-stdout" "The pod's log." "stdout";
      extra = file "more" "A file." "/tmp/audit.log";
      off.auditLog.enabled = false;
      more.settings.audit = [ extra ];
      got = {
        default = auditOf { };
        more = auditOf more;
        off = auditOf off;
        offMore = auditOf (off // more);
      };
    in
    got == {
      default = [ own ];
      more = [
        own
        extra
      ];
      off = null;
      offMore = [ extra ];
    }
    || throw "openbao audit log: ${builtins.toJSON got}";
  openbao-env-owned =
    evalFails (clusterWith {
      config = declared // {
        env.BAO_SEAL_TYPE = "shamir";
      };
    })
    && !(evalFails (clusterWith {
      config = declared // {
        env.BAO_LOG_LEVEL = "debug";
      };
    }));

  # With a prometheus dependency, a second listener serves only the metrics
  # without TLS or a token, the telemetry keys the rules read are set and
  # refused in settings, and the ServiceMonitor asks for Prometheus text.
  # Without one, none of that renders and settings may set the keys.
  openbao-metrics-listener =
    let
      listeners = c: (serverConfigOf c).listener;
      metricsListener = builtins.elemAt (listeners monitoredCluster) 1;
      monitor = find monitoredCluster "ServiceMonitor" "openbao";
      service = find monitoredCluster "Service" "openbao-metrics";
      withPrefix =
        modules:
        clusterWith {
          config = declared // {
            settings.telemetry.metrics_prefix = "bao";
          };
          inherit modules;
        };
    in
    (
      builtins.length (listeners cluster) == 1
      && !((serverConfigOf cluster) ? telemetry)
      && find cluster "Service" "openbao-metrics" == null
      && builtins.length (listeners monitoredCluster) == 2
      &&
        metricsListener.tcp == {
          address = "[::]:8202";
          tls_disable = true;
          telemetry = {
            metrics_only = true;
            unauthenticated_metrics_access = true;
          };
        }
      && (serverConfigOf monitoredCluster).telemetry.disable_hostname
      && service.spec.publishNotReadyAddresses
      && (builtins.head monitor.spec.endpoints).params == { format = [ "prometheus" ]; }
      && (builtins.head monitor.spec.endpoints).path == "/v1/sys/metrics"
      && evalFails (withPrefix [ withPrometheus ])
      && !(evalFails (withPrefix [ ]))
    )
    || throw "openbao metrics listener: ${builtins.toJSON (listeners monitoredCluster)}";

  # The rules select the metrics Service, need a prometheus dependency and
  # metrics.enabled, and add the per-pod seal and Raft rules with three
  # replicas.
  openbao-alerts =
    let
      rulesOf = c: alertRulesOf "PrometheusRule" "openbao" (manifests c);
      one = rulesOf (clusterWith {
        modules = [
          singleNode
          withPrometheus
        ];
      });
      three = rulesOf (clusterWith {
        modules = [
          multiZone
          withPrometheus
        ];
      });
      backedUp = rulesOf (clusterWith {
        modules = [
          withPrometheus
          withBackup
        ];
      });
      weekly =
        backup:
        clusterWith {
          config.backup = {
            schedule = "17 3 * * 0";
          }
          // backup;
          modules = [
            withPrometheus
            withBackup
          ];
        };
      backupRules = [
        "OpenBaoBackupMissing"
        "OpenBaoBackupNeverCompleted"
      ];
      replicated = [
        "OpenBaoSealed"
        "OpenBaoRaftUnhealthy"
      ];
      sel = ''namespace="secrets",service="openbao-metrics"'';
    in
    (
      allSelect sel one
      && allSelect sel three
      && one ? OpenBaoDown
      && one ? OpenBaoAllSealed
      && !lib.any (n: one ? ${n}) replicated
      && lib.all (n: three ? ${n}) replicated
      && lib.all (n: backedUp ? ${n} && !(one ? ${n})) backupRules
      # A day by default. A weekly backup needs a longer limit.
      && lib.hasSuffix "> 86400" backedUp.OpenBaoBackupMissing.expr
      && evalFails (weekly { })
      && !(evalFails (weekly {
        maxAge = "15d";
      }))
      && rulesOf cluster == null
      &&
        rulesOf (clusterWith {
          config = declared // {
            metrics.enabled = false;
          };
          modules = [ withPrometheus ];
        }) == null
    )
    || throw "openbao alerts: one ${builtins.toJSON (builtins.attrNames one)}, three ${builtins.toJSON (builtins.attrNames three)}";

  # Patch releases of one minor release count as one version.
  openbao-data-version =
    let
      got = dataVersionsOf (
        manifests (clusterWith {
          config = declared // {
            image.tag = "2.7.3";
          };
        })
      );
    in
    got == { "StatefulSet/openbao" = "2.7"; } || throw "openbao data versions: ${builtins.toJSON got}";

  # With a bucket, a CronJob saves snapshots under a role that may do only
  # that. The restore is suspended, signs in as the reconcile Job, and names
  # no backup of its own. Without a bucket none of it renders.
  openbao-backup =
    let
      cron = name: (find backupCluster "CronJob" name).spec;
      podOf = name: (cron name).jobTemplate.spec.template.spec;
      data = (find backupCluster "ConfigMap" "openbao-reconcile").data;
      backupRole = builtins.fromJSON data."role.kix-backup.json";
      mountsToken = c: lib.any (m: m.name == "token") c.volumeMounts;
      envOf = c: lib.listToAttrs (map (e: lib.nameValuePair e.name (e.value or null)) c.env);
      pods = map podOf [
        "openbao-backup"
        "openbao-restore"
      ];
      policies = map (m: m.metadata.name) (ofKind "CiliumNetworkPolicy" (manifests backupCluster));
      plain = manifests cluster;
      got = {
        onlySnapshots =
          data."policy.kix-backup.hcl" == ''path "sys/storage/raft/snapshot" { capabilities = ["read"] }'';
        roleBinds =
          backupRole.bound_service_account_names == [ "openbao-backup" ]
          && backupRole.bound_service_account_namespaces == [ "secrets" ]
          && backupRole.token_policies == [ "kix-backup" ];
        reconcileMayRestore =
          builtins.elem "sys/storage/raft/snapshot-force" (pathsOf data."reconcile.hcl")
          && (bootstrapRequests backupCluster).reconcile-policy.data.policy == data."reconcile.hcl";
        runs = !((cron "openbao-backup").suspend or false) && (cron "openbao-restore").suspend;
        accounts =
          map (p: p.serviceAccountName) pods == [
            "openbao-backup"
            "openbao-reconcile"
          ];
        # Only OpenBao's container can read the token.
        tokens = lib.all (
          p:
          p.automountServiceAccountToken == false
          && lib.all (c: mountsToken c == lib.hasInfix "/openbao" c.image) (p.initContainers ++ p.containers)
        ) pods;
        namesNoBackup = lib.all (c: (envOf c).SNAPSHOT == "") (
          (podOf "openbao-restore").initContainers ++ (podOf "openbao-restore").containers
        );
        egress = lib.all (n: builtins.elem n policies) [
          "openbao-backup-bucket"
          "openbao-restore-bucket"
        ];
        absentWithoutBucket =
          ofKind "CronJob" plain == [ ]
          && !((find cluster "ConfigMap" "openbao-reconcile").data ? "policy.kix-backup.hcl")
          && !(builtins.elem "sys/storage/raft/snapshot-force" (
            pathsOf (find cluster "ConfigMap" "openbao-reconcile").data."reconcile.hcl"
          ));
      };
    in
    lib.all lib.id (builtins.attrValues got) || throw "openbao backup: ${builtins.toJSON got}";

  # While the key changes, the server reads both keys under their names, a
  # changed previous key restarts the pods, and the reconcile Job may hand
  # over leadership. Without a change, none of that renders.
  openbao-key-change =
    let
      c = clusterWith {
        config = lib.recursiveUpdate declared {
          seal = {
            keyId = "2";
            previousKeyId = "1";
          };
        };
        modules = [ withPreviousKey ];
      };
      template = (find c "StatefulSet" "openbao").spec.template;
      mounts = map (m: m.mountPath) (containerOf c).volumeMounts;
      envOf =
        cl:
        lib.listToAttrs (
          map (e: lib.nameValuePair e.name (e.value or null))
            (builtins.head (find cl "Job" "openbao-reconcile").spec.template.spec.containers).env
        );
      policyOf = cl: pathsOf (find cl "ConfigMap" "openbao-reconcile").data."reconcile.hcl";
      got = {
        seal =
          (serverConfigOf c).seal.static == {
            current_key_id = "2";
            current_key = "file:///openbao/unseal/key";
            previous_key_id = "1";
            previous_key = "file:///openbao/previous-unseal/key";
          };
        mounted = builtins.elem "/openbao/previous-unseal" mounts;
        restarts = lib.any (lib.hasInfix "previousUnsealKey") (
          builtins.attrNames template.metadata.annotations
        );
        job = (envOf c).PREVIOUS_KEY_ID == "1" && builtins.elem "sys/step-down" (policyOf c);
        absent =
          (envOf cluster).PREVIOUS_KEY_ID == ""
          && !(builtins.elem "sys/step-down" (policyOf cluster))
          && !((serverConfigOf cluster).seal.static ? previous_key);
      };
    in
    lib.all lib.id (builtins.attrValues got) || throw "openbao key change: ${builtins.toJSON got}";

  # Both halves of a key change or neither, no shamir seal, and two
  # different names. Each refusal builds a cluster with one fault.
  openbao-key-change-refusals =
    let
      fails =
        seal: modules:
        evalFails (clusterWith {
          config = { inherit seal; };
          inherit modules;
        });
      change = {
        keyId = "2";
        previousKeyId = "1";
      };
    in
    !(fails change [ withPreviousKey ])
    && fails change [ ]
    && fails { } [ withPreviousKey ]
    && fails (change // { type = "shamir"; }) [ withPreviousKey ]
    && refusedOnlyBy {
      seal = change // {
        keyId = "1";
      };
    } "cannot tell the two keys apart";

  # The refusals around the backup: the two names the package writes, the
  # shamir seal, and a key that may not do both. The last three build a
  # cluster, beside the same cluster without the fault.
  openbao-backup-refusals =
    let
      fails =
        config: extra:
        evalFails (clusterWith {
          inherit config;
          modules = [ (backupTo extra) ];
        });
    in
    refusedOnlyBy { policies.kix-backup = ""; } "Rename the policy"
    && refusedOnlyBy { kubernetesAuth.roles.kix-backup = role [ ]; } "Rename the role"
    && !(fails declared {
      permissions = {
        read = true;
        write = true;
      };
    })
    && fails declared { permissions.write = false; }
    && fails declared { permissions.read = false; }
    && !(evalFails (clusterWith {
      config.seal.type = "shamir";
    }))
    && fails { seal.type = "shamir"; } { };
}
