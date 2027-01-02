# vcluster: a vCluster virtual cluster (open-source tier) running on the
# host cluster, one instance per virtual cluster.
#
# The package renders what the vCluster chart renders for the settings it
# enables: the control plane (a StatefulSet on embedded SQLite, or a
# Deployment on an etcd StatefulSet the package deploys, as the `store`
# option says), its Services, its
# config Secret `vc-config-<instance>`, its ServiceAccounts, and the Role
# and ClusterRole the enabled sync features need. vCluster reads its whole
# configuration from that Secret and parses it strictly, with no defaults
# of its own, so the package writes upstream's `config/values.yaml` at the
# pinned release (defaults.json) with its own settings and `settings` merged
# over it. Each virtual cluster runs its own CoreDNS, which vCluster
# deploys inside it, so on the host it is a pod like any tenant pod.
#
# Dependencies:
#   storageClasses (optional)  storageClassName of the control plane's
#                              volumes when `storage.storageClassName` is
#                              unset; absent means the cluster default
#   encryptionKey (optional)   encrypts the Secrets in the store, and decrypts
#   decryptionKey (optional)   only decrypts, while a key changes
#                              Both hold the key `key`: see Encryption
#
# Minimal instance (one virtual cluster per environment on a shared host,
# evaluated in clusters/test-vcluster.nix):
#
#   instances.vc-env-a.env-a.package = packages.experimental.vcluster;
#
# Image: the open-source build `ghcr.io/loft-sh/vcluster-oss`. The package
# types none of the licensed options and refuses none of them. A licensed
# feature set through `settings` makes the control plane exit at start,
# which is what the open-source image does without a licence.
#
# Tenant objects on the host: vCluster copies each tenant's pods, Services,
# claims, NetworkPolicies, and the ConfigMaps and Secrets a pod uses into
# the instance's namespace, named `<object>-x-<namespace>-x-<instance>`. The
# package sets `experimental.syncSettings.setOwner = false`, so those
# copies have no owner. With upstream's default (`true`) the vCluster
# Service owns them, and deleting or replacing that Service makes the
# garbage collector delete every tenant pod and claim within seconds.
#
# Removing an instance: the control plane's data lives in the claim
# `data-<instance>-0` (store `sqlite`) or `data-<instance>-etcd-<n>`
# (store `etcd`). Kix counts a StatefulSet with claim templates as
# holding data and marks it so in a plan and in `kix gc`. Both StatefulSets
# keep their claims when they are deleted
# (`persistentVolumeClaimRetentionPolicy.whenDeleted = Retain`). Deleting
# the instance leaves the tenants' copied objects on the host, running and
# with their data, because nothing owns them. Losing the control plane's
# claims while those objects remain is the dangerous case: a fresh install
# under the same name finds them by their labels and deletes them, claims
# included, within seconds. To delete a virtual cluster on purpose, delete
# its namespace, or delete the objects that carry
# `vcluster.loft.sh/managed-by=<instance>`,
# `vcluster.loft.sh/belongs-to=<instance>`, `vcluster-name=<instance>`, and
# `release=<instance>`.
#
# Store and availability: `store = "sqlite"` (the default) runs one
# control-plane replica on embedded SQLite, at availability `none` only.
# `store = "etcd"` runs three control-plane replicas on three etcd members
# the package deploys, at `pod`, `node`, or `zone`. The build refuses any
# other pairing, so raising `cluster.availability.default` fails on a
# SQLite instance instead of moving it to another store. Every replica
# serves the API, and the syncer elects a leader through a Lease in the
# host namespace. The API server lists the three etcd members in
# `--etcd-servers`, so a hung member does not hold every request on one
# Service address. Kix derives the spread and the disruption budgets of
# both workloads.
#
# Changing the store of a live virtual cluster copies no data. From
# `sqlite` to `etcd`, vCluster starts on the empty etcd (config/config.go,
# ValidateStoreChanges, upstream allows the move), and the empty control
# plane deletes the tenants' objects on the host. A plan of that change
# shows the store's StatefulSet replaced, and `kix deploy` stops unless
# `--accept-migrations` is passed. Do not pass it for a live virtual
# cluster. From `etcd` to `sqlite`, vCluster refuses to start: it records
# the store it started on in the annotation `vcluster.loft.sh/store` on
# the config Secret and refuses that move (pkg/setup/config/config.go
# upstream).
#
# Encryption. Without `encryptionKey`, the virtual cluster's Secrets are in
# its store as plain text. With it, the virtual cluster's API server encrypts
# them before it writes them:
#
#   instances.vc-env-a.env-a.deps.encryptionKey = ref.vc-env-a.store-key;
#   instances.vc-env-a.store-key = {
#     package = packages.secret;
#     config.source = ./secrets/store-key.sops.yaml;  # openssl rand -base64 32
#     config.keys = [ "key" ];
#   };
#
# What it protects: the store's volumes, and copies of them, such as
# snapshots and backups. Whoever has only those cannot read the Secrets.
#
# What it does not protect:
#   - From administrators of the host cluster, and everyone who may read
#     Secrets in the instance's namespace there. The key is a Secret in it,
#     and vCluster copies each Secret that a pod uses into it. Those copies
#     are in the host's own store: encrypt that one too.
#   - From administrators of the virtual cluster, who read Secrets through
#     its API server.
#   - Objects of other kinds, such as ConfigMaps.
#   - What was written before. The store's files can still hold the old plain
#     text after all Secrets are written again, and earlier backups keep it.
#     Give a new virtual cluster its key from the first start. On an existing
#     one, change a Secret's value if that matters.
#
# Keep a copy of the key outside both clusters. Without it, no Secret in the
# store or in a backup of it can be read again. If the Secret with the key is
# missing, the control plane does not start; it never starts unencrypted.
#
# On a virtual cluster that exists, each of these is one deploy. Wait until
# it is complete. With three replicas they restart one at a time, so each
# must be able to read a key before the first one writes with it.
#
#   To start: 1. `decryptionKey` = the key. 2. `encryptionKey` = the key,
#     and no `decryptionKey`. 3. Write all Secrets again.
#   To change the key: 1. `decryptionKey` = the new key. 2. Swap the two.
#     3. Write all Secrets again. 4. Remove `decryptionKey`.
#   To stop: 1. `decryptionKey` = the key, and no `encryptionKey`. 2. Write
#     all Secrets again. 3. Remove `decryptionKey`.
#
# One replica needs no step 1 to start, and may swap the keys at once. To
# write all Secrets again, with the kubeconfig of the virtual cluster:
#
#   kubectl get secrets --all-namespaces -o json | kubectl replace -f -
#
# Repeat it if it reports a conflict: something else changed that Secret
# meanwhile. A Secret that was not written again keeps its old form.
#
# A store restored from a backup needs the key it was written with. With
# another key, or none, the API server starts and never becomes ready. Its
# log, and its answer for a Secret, say `no matching key was found` or
# `identity transformer tried to read encrypted data`. Nothing is lost: give
# it the right key with the next deploy. Objects that it wrote meanwhile are
# encrypted with the other key, so keep that one as `decryptionKey` until all
# Secrets are written again.
#
# An etcd member that loses its claim cannot rejoin: it starts empty with
# `--initial-cluster-state=new`, as every member does in the chart.
# Replacing it needs `etcdctl member remove` and `member add` by hand, and
# the new member must start with `--initial-cluster-state=existing`, which
# the package does not render.
#
# Settings the package owns, each locked in `settings`:
#   experimental.syncSettings.setOwner = false   (see above)
#   telemetry.enabled = false
#   sync.toHost.networkPolicies.enabled = true   NetworkPolicies a tenant
#     writes reach the host and the host's enforcer
#   sync.toHost.pods.useSecretsForSATokens = true   tenant ServiceAccount
#     tokens go into host Secrets instead of annotations on host pods, which
#     anyone who can read pods could read
#     (pkg/controllers/resources/pods/translate/translator.go upstream)
#   policies.podSecurityStandard, sync.fromHost.storageClasses,
#     sync.fromHost.nodes, networking.replicateServices.fromHost   from the
#     typed options
#   exportKubeConfig.server   the in-cluster endpoint, so the kubeconfig in
#     `vc-<instance>` works from inside the host cluster, and only there.
#     The package also adds the Service's full name to
#     `controlPlane.proxy.extraSANs`, since vCluster's serving certificate
#     names only `<instance>.<namespace>`.
#   networking.advanced.clusterDomain   the host's domain. vCluster
#     names etcd's certificate with it (pkg/certs/ensure.go upstream), and the
#     etcd members advertise names in the host's domain.
#   controlPlane.statefulSet, controlPlane.backingStore,
#     controlPlane.service, controlPlane.proxy.port,
#     controlPlane.advanced.serviceAccount and workloadServiceAccount,
#     controlPlane.distro.k8s image and container settings,
#     controlPlane.coredns.enabled, embedded, and deployment.image,
#     controlPlane.distro.k8s.apiServer.extraArgs (from
#     `apiServer.extraArgs`, after `--etcd-servers` with store `etcd`),
#     exportKubeConfig.secret, rbac   what the package renders itself, or
#     what `out` publishes
#   sync.toHost.namespaces, privateNodes   other topologies, with other RBAC
#
# The config Secret is configuration: it holds no credential the package
# writes.
#
# Network policy: the control plane gets egress to the host API server and
# to DNS from its RBAC, and to etcd from the addresses its API server
# reads. Etcd members reach each other as StatefulSet peers. A client in
# the build that reads `out.inClusterEndpoint` gets ingress to port 8443
# from the graph; a port-forward from the deploying machine is not subject to
# network policy. vCluster creates the tenant pods on the host, so the
# package writes their policies itself, selecting by the labels vCluster
# sets on every copy (`vcluster.loft.sh/managed-by`,
# `vcluster.loft.sh/namespace`), which a tenant cannot set:
#   tenant pods -> the virtual cluster's CoreDNS, 1053 UDP and TCP
#   tenant pods -> the API server, 8443 (the `kubernetes` Service inside)
#   CoreDNS -> the node's resolver, port 53 (CoreDNS runs with
#     `dnsPolicy: Default` and forwards to /etc/resolv.conf)
#   API server -> tenant pods, every port, for admission webhooks served
#     inside and the API server's proxy to pods and Services
# Nothing lets tenant pods reach each other or the outside. Under the
# namespace's default deny those pods are already isolated, so these rules
# and the NetworkPolicies a tenant writes inside (which vCluster copies to
# the host) add up.
#
# `out` (the cluster contract, `kix.contracts.experimental.cluster`):
#   out.inClusterEndpoint  "https://<instance>.<namespace>.svc.<domain>:443",
#                     which resolves only inside the host cluster
#   out.credentials   the Secret `vc-<instance>` that vCluster writes, key
#                     `config`: a kubeconfig for an administrator of the
#                     virtual cluster, with its CA, pointing at
#                     `inClusterEndpoint`. Consumers in other namespaces
#                     cannot read it (`meta.scope = "namespace"`).
#   out.facts         { kubernetesVersion; clusterDomain; storageClassSync;
#                     networkPolicySync; podSecurity;
#                     dns = { podLabels; port; }; apiServerPort; }
#                     `kubernetesVersion` comes from `kubernetesImage.tag`.
#                     `clusterDomain` is the host's, which the package
#                     gives the virtual cluster.
#                     `dns` is CoreDNS as seen inside: its labels in the
#                     virtual `kube-system`, and its pod port, which a
#                     NetworkPolicy written inside must name instead of the
#                     Service's port 53
#   out.version       the vCluster version `image.tag` names
#
# Escape hatches: `settings`, merged over vCluster's configuration file,
# with the locked paths above. Each sync feature `settings` turns on gets
# the RBAC rule the chart's role templates give it. `settings` that only
# the chart reads, and features whose RBAC the package does not derive,
# are refused with the reason.
#
# Limits: open-source tier only; generic custom resource sync, embedded
# etcd, and an external database need a licence. The `vcluster snapshot`
# volume rules are not granted, so snapshots that include volumes fail.
# The control plane has no CPU limit, as in the chart. A virtual cluster is
# as available as its control plane: at `none`, a restart pauses every
# repair inside it. During a store outage the liveness probe restarts no
# replica, but the replica that leads the inner kube-controller-manager
# exits when it loses that lease, which the store holds, and restarts. The
# start probe allows the chart's 30 minutes, and the
# Deployment's progress deadline follows it, but `kix deploy` gives up
# after `--timeout` (3 minutes by default) without progress, so a slower
# first start needs a longer `--timeout`. Tenant pods run under the host
# namespace's Pod Security level as well as under vCluster's own check of
# `podSecurity`. At `privileged`, tenants run privileged pods on the host's
# nodes. The package declares that with `scope.createdPods`, so the cluster
# must approve it in `approve.createdPods.privileged`, and that approval
# sets the host namespace's level to `privileged`.
#
# Under default deny, application traffic inside a virtual cluster flows
# only where the NetworkPolicies written inside allow it.
# vCluster copies them to the host scoped to this virtual cluster's pods,
# so pod, namespace, named-port, and ipBlock rules keep their meaning.
# Such a policy cannot name a host pod or Service, including a Service
# replicated in through `replicateServices`; traffic to or from host
# workloads needs a policy on the host. A rule with an empty peer
# (`ingress: [{}]`, `egress: [{}]`) reaches the host unchanged and allows
# every pod on the host, other virtual clusters' pods included. A
# ClusterIP Service that Kix creates inside the virtual cluster settles on
# the second deploy: vCluster 0.38.0 recreates a Service created by
# server-side apply, and its own field manager then co-owns the fields.
# `kix check` and a deploy were run on kind with Cilium; managed clouds are
# untested. The package
# has no monitor or alerts yet.
#
# Upgrades: 0.38.1 reads the SQLite store that 0.38.0 wrote, and going
# back to 0.38.0 works by deploying the earlier package. Both directions
# were run on kind with store `sqlite`, with tenant objects and a claim
# kept across each move. The etcd store was not tested across the move.
#
# Moving to another release: set `release` and the digests of `image`,
# `kubernetesImage`, `etcd.image`, and `coredns.image`, replace
# defaults.json with upstream's config/values.yaml at the tag
# (`yq -o json config/values.yaml`), compare the chart's role templates
# with `roleRules` and `clusterRoleRules`, and compare the chart's
# statefulset.yaml and etcd-statefulset.yaml with the workloads here.
# vCluster upgrades one minor release at a time.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "0.38.1";

  name = scope.instanceName;
  ns = scope.namespaceName;

  upstreamDefaults = builtins.fromJSON (builtins.readFile ./defaults.json);

  # Above `none` the store is a deployed etcd of three members, which
  # survive the loss of one. The build refuses a `store` option that does
  # not match.
  replicas = kix.availability.pick availability {
    none = 1;
    pod = 3;
    node = 3;
    zone = 3;
  };

  # etcd's default backend quota (`--quota-backend-bytes`, which the chart
  # leaves unset). etcd maps the whole backend file into memory.
  etcdQuotaGi = 2;

  # The chart's start probe window, 300 tries 6 s apart.
  startupSeconds = 1800;

  apiPort = 8443;
  dnsPort = 1053;
  # The labels vCluster puts on every pod it copies to the host for this
  # virtual cluster. A tenant cannot set them: vCluster overwrites its own
  # `vcluster.loft.sh/*` labels on the copy.
  tenantLabels."vcluster.loft.sh/managed-by" = name;
  # The labels of the virtual cluster's CoreDNS inside it, in its
  # `kube-system`. A NetworkPolicy written inside selects it by these.
  dnsLabels."k8s-app" = "vcluster-kube-dns";
  # The same pod's copy on the host. A tenant pod in another virtual
  # namespace can carry `k8s-app`, but not these `vcluster.loft.sh/*` labels.
  dnsHostLabels = dnsLabels // tenantLabels // { "vcluster.loft.sh/namespace" = "kube-system"; };

  # vCluster's CLI finds the control plane and etcd pods by these labels
  # (pkg/lifecycle/lifecycle.go, pkg/cli/certs/rotate_helm.go upstream).
  upstreamLabels = component: {
    app = component;
    release = name;
  };

  # The uid and group of upstream's rootless test (e2e/vcluster-rootless.yaml).
  rootless = {
    runAsNonRoot = true;
    runAsUser = 12345;
    runAsGroup = 12345;
  };
  containerSecurity = rootless // {
    allowPrivilegeEscalation = false;
    capabilities.drop = [ "ALL" ];
    readOnlyRootFilesystem = true;
    seccompProfile.type = "RuntimeDefault";
  };

  isOn = v: v == true || v == "true";
  namespacedName = lib.types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?/[a-z0-9]([-a-z0-9]*[a-z0-9])?";
  # Each workload selects on its own component, so the API Service selects
  # no etcd member. vCluster copies a tenant pod's labels to the host
  # unchanged except `release` and its own `vcluster.loft.sh/*` labels, so
  # `release` keeps a tenant pod out of these selectors and policies.
  componentLabels =
    component:
    scope.selectorLabels
    // {
      "app.kubernetes.io/component" = component;
      release = name;
    };
  nonEmpty = v: (builtins.isList v || builtins.isAttrs v) && v != [ ] && v != { };
  at = cfg: path: lib.attrByPath path null cfg;

  # Paths the package writes, or renders objects for, itself.
  lockedPaths = [
    "experimental.syncSettings.setOwner"
    "telemetry.enabled"
    "sync.toHost.networkPolicies.enabled"
    "sync.toHost.pods.useSecretsForSATokens"
    "sync.toHost.namespaces"
    "sync.fromHost.storageClasses.enabled"
    "sync.fromHost.nodes.enabled"
    "sync.fromHost.nodes.selector"
    "policies.podSecurityStandard"
    "networking.replicateServices.fromHost"
    "exportKubeConfig.server"
    "networking.advanced.clusterDomain"
    "controlPlane.statefulSet"
    "controlPlane.backingStore"
    "controlPlane.service"
    "controlPlane.proxy.port"
    "controlPlane.coredns.deployment.image"
    "controlPlane.advanced.serviceAccount"
    "controlPlane.advanced.workloadServiceAccount"
    "controlPlane.coredns.enabled"
    "controlPlane.coredns.embedded"
    "controlPlane.distro.k8s.image"
    "controlPlane.distro.k8s.imagePullPolicy"
    "controlPlane.distro.k8s.resources"
    "controlPlane.distro.k8s.securityContext"
    {
      path = "controlPlane.distro.k8s.apiServer.extraArgs";
      use = "apiServer.extraArgs";
      id = "K6311";
    }
    "exportKubeConfig.secret"
    "privateNodes"
    "rbac"
  ];

  # Settings only the chart reads, or features whose RBAC this package does
  # not derive. Each is off in defaults.json.
  refused = [
    {
      path = "policies.resourceQuota.enabled";
      reason = "only the upstream vCluster Helm chart reads this setting to create a ResourceQuota, and this package does not render one";
    }
    {
      path = "policies.limitRange.enabled";
      reason = "only the upstream vCluster Helm chart reads this setting to create a LimitRange, and this package does not render one";
    }
    {
      path = "policies.networkPolicy.enabled";
      reason = "only the upstream vCluster Helm chart reads this setting to create NetworkPolicies, and Kix generates host network policies instead";
    }
    {
      path = "controlPlane.ingress.enabled";
      reason = "only the upstream vCluster Helm chart reads this setting to create an Ingress, and this package does not render one";
    }
    {
      path = "controlPlane.tlsRoute.enabled";
      reason = "only the upstream vCluster Helm chart reads this setting to create a TLSRoute, and this package does not render one";
    }
    {
      path = "controlPlane.serviceMonitor.enabled";
      reason = "only the upstream vCluster Helm chart reads this setting to create a ServiceMonitor, and this package does not render one";
    }
    {
      path = "controlPlane.advanced.podDisruptionBudget.enabled";
      reason = "Kix generates PodDisruptionBudgets from the instance's availability level instead";
    }
    {
      path = "sync.toHost.customResources";
      list = true;
      reason = "this package does not generate host RBAC rules for custom resources";
    }
    {
      path = "sync.fromHost.customResources";
      list = true;
      reason = "this package does not generate host RBAC rules for custom resources";
    }
    {
      path = "sync.fromHost.configMaps.enabled";
      reason = "this package does not generate host RBAC rules for ConfigMaps in other namespaces";
    }
    {
      path = "sync.fromHost.secrets.enabled";
      reason = "this package does not generate host RBAC rules for Secrets in other namespaces";
    }
    {
      path = "plugins";
      list = true;
      reason = "this package does not generate host RBAC rules for vCluster plugins";
    }
    {
      path = "experimental.nodeMonitors";
      list = true;
      reason = "this package does not generate host RBAC rules for ServiceMonitors";
    }
  ]
  ++
    map
      (integration: {
        path = "integrations.${integration}.enabled";
        reason = "this package does not generate host RBAC rules for the ${integration} integration";
      })
      [
        "certManager"
        "externalSecrets"
        "istio"
        "kubeVirt"
        "metricsServer"
      ];

  # One RBAC rule per chart rule, for the features `cfg` turns on
  # (chart/templates/role.yaml and clusterrole.yaml upstream).
  rbacRules =
    {
      cfg,
      k8sVersion,
    }:
    let
      inherit (scope.rbac)
        allow
        core
        group
        sub
        ;
      rw = [
        "create"
        "delete"
        "patch"
        "update"
        "get"
        "list"
        "watch"
      ];
      read = [
        "get"
        "list"
        "watch"
      ];
      patchUpdate = [
        "patch"
        "update"
      ];
      apps = group "apps" [
        "statefulsets"
        "replicasets"
        "deployments"
      ];
      events = group "events.k8s.io" [ "events" ];
      discovery = group "discovery.k8s.io" [ "endpointslices" ];
      leases = group "coordination.k8s.io" [ "leases" ];
      networking = group "networking.k8s.io" [
        "networkpolicies"
        "ingresses"
        "ingressclasses"
      ];
      gateway = group "gateway.networking.k8s.io" [
        "gateways"
        "httproutes"
        "tlsroutes"
        "backendtlspolicies"
        "referencegrants"
        "gatewayclasses"
      ];
      policy = group "policy" [ "poddisruptionbudgets" ];
      snapshots = group "snapshot.storage.k8s.io" [
        "volumesnapshots"
        "volumesnapshotcontents"
        "volumesnapshotclasses"
      ];
      resource = group "resource.k8s.io" [
        "resourceclaims"
        "resourceclaimtemplates"
        "deviceclasses"
      ];
      storage = group "storage.k8s.io" [
        "storageclasses"
        "csinodes"
        "csidrivers"
        "csistoragecapacities"
      ];
      scheduling = group "scheduling.k8s.io" [ "priorityclasses" ];
      nodeClass = group "node.k8s.io" [ "runtimeclasses" ];
      apiextensions = group "apiextensions.k8s.io" [ "customresourcedefinitions" ];

      on = path: isOn (at cfg path);
      toHost =
        feature:
        on [
          "sync"
          "toHost"
          feature
          "enabled"
        ];
      fromHost =
        feature:
        on [
          "sync"
          "fromHost"
          feature
          "enabled"
        ];
      gatewayApi =
        feature:
        on [
          "sync"
          "toHost"
          "gatewayApi"
          feature
          "enabled"
        ];
      gatewayAll = on [
        "sync"
        "toHost"
        "gatewayApi"
        "enabled"
      ];
      routes =
        gatewayAll || gatewayApi "httpRoutes" || gatewayApi "tlsRoutes" || gatewayApi "backendTLSPolicies";
      nodes = fromHost "nodes";
      proxyKubelets =
        on [
          "networking"
          "advanced"
          "proxyKubelets"
          "byIP"
        ]
        || on [
          "networking"
          "advanced"
          "proxyKubelets"
          "byHostname"
        ];
      scheduler =
        on [
          "controlPlane"
          "distro"
          "k8s"
          "scheduler"
          "enabled"
        ]
        || on [
          "controlPlane"
          "advanced"
          "virtualScheduler"
          "enabled"
        ]
        || on [
          "sync"
          "toHost"
          "pods"
          "hybridScheduling"
          "enabled"
        ];
      resizable = k8sVersion == null || kix.versionAtLeast k8sVersion "1.35";
      when = c: rules: if c then rules else [ ];
    in
    {
      role = [
        (allow rw [
          core.configmaps
          core.secrets
          core.services
          core.pods
          (sub "attach" core.pods)
          (sub "portforward" core.pods)
          (sub "exec" core.pods)
          core.persistentvolumeclaims
        ])
        (allow patchUpdate [
          (sub "status" core.pods)
          (sub "ephemeralcontainers" core.pods)
        ])
        (when resizable (allow patchUpdate (sub "resize" core.pods)))
        (allow [
          "get"
          "list"
          "watch"
          "patch"
          "update"
        ] (builtins.attrValues (removeAttrs apps [ "__functor" ])))
        (allow read [
          core.endpoints
          (sub "log" core.pods)
        ])
        (allow [
          "create"
          "get"
          "list"
          "watch"
        ] core.events)
        (allow [
          "create"
          "get"
          "list"
          "watch"
        ] events.events)
        (when (toHost "endpoints") (
          allow [
            "create"
            "delete"
            "patch"
            "update"
          ] core.endpoints
        ))
        (when (toHost "endpointSlices") (allow rw discovery.endpointslices))
        # The syncer always takes its Lease, whatever the replica count.
        (allow rw leases.leases)
        (when (toHost "ingresses") (allow rw networking.ingresses))
        (when (gatewayAll || gatewayApi "gateways") (allow rw gateway.gateways))
        (when (gatewayAll || gatewayApi "httpRoutes") (allow rw gateway.httproutes))
        (when (gatewayApi "tlsRoutes") (allow rw gateway.tlsroutes))
        (when (gatewayApi "backendTLSPolicies") (allow rw gateway.backendtlspolicies))
        (when (isOn (
          at cfg [
            "sync"
            "toHost"
            "gatewayApi"
            "referenceGrants"
            "enabled"
          ]
        )) (allow rw gateway.referencegrants))
        (when (
          routes
          && !isOn (
            at cfg [
              "sync"
              "toHost"
              "gatewayApi"
              "referenceGrants"
              "enabled"
            ]
          )
        ) (allow read gateway.referencegrants))
        (when (toHost "networkPolicies") (allow rw networking.networkpolicies))
        (when (toHost "volumeSnapshots") (allow rw snapshots.volumesnapshots))
        (when (toHost "resourceClaims") (allow rw resource.resourceclaims))
        (when (toHost "resourceClaims") (allow patchUpdate (sub "status" resource.resourceclaims)))
        (when (toHost "resourceClaimTemplates") (allow rw resource.resourceclaimtemplates))
        (when (toHost "serviceAccounts") (allow rw core.serviceaccounts))
        (when (toHost "podDisruptionBudgets") (allow rw policy.poddisruptionbudgets))
      ];
      cluster = [
        (when nodes (
          allow
            [ "get" "watch" "list" ]
            [
              core.pods
              core.nodes
              (sub "status" core.nodes)
            ]
        ))
        (when (nodes && proxyKubelets) (
          allow
            [ "get" ]
            [
              (sub "metrics" core.nodes)
              (sub "stats" core.nodes)
              (sub "proxy" core.nodes)
            ]
        ))
        (when
          (
            nodes
            && on [
              "sync"
              "fromHost"
              "nodes"
              "syncBackChanges"
            ]
          )
          (
            allow patchUpdate [
              core.nodes
              (sub "status" core.nodes)
            ]
          )
        )
        (when scheduler (
          allow read [
            storage.storageclasses
            storage.csinodes
            storage.csidrivers
            storage.csistoragecapacities
          ]
        ))
        (when (fromHost "storageClasses") (allow read storage.storageclasses))
        (when (fromHost "csiNodes") (allow read storage.csinodes))
        (when (fromHost "csiDrivers") (allow read storage.csidrivers))
        (when (fromHost "csiStorageCapacities") (allow read storage.csistoragecapacities))
        (when (toHost "persistentVolumes") (allow rw core.persistentvolumes))
        (when (fromHost "ingressClasses") (allow read networking.ingressclasses))
        (when (fromHost "gatewayClasses" || fromHost "gateways" || gatewayAll) (
          allow read gateway.gatewayclasses
        ))
        (when (fromHost "gateways") (allow read gateway.gateways))
        (when (fromHost "runtimeClasses") (allow read nodeClass.runtimeclasses))
        (when (toHost "storageClasses") (allow rw storage.storageclasses))
        (when (toHost "priorityClasses" || fromHost "priorityClasses") (
          allow rw scheduling.priorityclasses
        ))
        (when (toHost "resourceClaims" || toHost "resourceClaimTemplates" || fromHost "deviceClasses") (
          allow read resource.deviceclasses
        ))
        (when (fromHost "volumeSnapshotClasses") (allow read snapshots.volumesnapshotclasses))
        (when (toHost "volumeSnapshotContents") (allow rw snapshots.volumesnapshotcontents))
        (when
          (nonEmpty (
            at cfg [
              "networking"
              "replicateServices"
              "fromHost"
            ]
          ))
          (
            allow read [
              core.services
              core.endpoints
            ]
          )
        )
        (when (
          fromHost "gateways" || fromHost "gatewayClasses" || gatewayAll || routes || gatewayApi "gateways"
        ) (allow read apiextensions.customresourcedefinitions))
      ];
    };
in
{
  meta = {
    version = release;
    description = "vCluster: virtual Kubernetes cluster running in a host namespace";
    owner = "platform";
    lifecycle = "stateful";
    defaultAliases = [ "cluster" ];
    # Consumers read the kubeconfig Secret `vc-<instance>`, which exists
    # only in the instance's namespace.
    scope = "namespace";
    # The host Kubernetes versions upstream tests and supports for the
    # current release. Upstream names no version that fails, so the package
    # sets no hard bound. Move `supported` with `release`.
    k8s.supported = {
      minVersion = "1.34";
      maxVersion = "1.36";
      source = "the Kubernetes compatibility matrix on vCluster's lifecycle policy page (vcluster.com/docs/vcluster/reference/lifecycle-policy)";
    };
  };

  options = {
    image = kix.options.image {
      repository = "ghcr.io/loft-sh/vcluster-oss";
      tag = release;
      digest = "sha256:bca084cbc79151e26a4f909edb6139e649541c477383ee4a6dd9819ce2ee44c7";
      description = "vCluster control-plane container image (open-source build).";
    };

    kubernetesImage = kix.options.image {
      repository = "ghcr.io/loft-sh/kubernetes";
      tag = "v1.36.8";
      digest = "sha256:1be6869612bb3d3a1965b61b29753a4fba8465f739a841743b1854c9f88c6ce7";
      description = "Container image providing the Kubernetes control-plane binaries (`kube-apiserver` and `kube-controller-manager`). Its `tag` sets the virtual cluster's Kubernetes version (vCluster ${release} defaults to `v1.36.8`).";
    };

    coredns.image = kix.options.image {
      repository = "docker.io/coredns/coredns";
      tag = "1.14.2";
      digest = "sha256:e7e6440cfd1e919280958f5b5a6ab2b184d385bba774c12ad2a9e1e4183f90d9";
      description = "CoreDNS container image deployed inside the virtual cluster.";
    };

    podSecurity = lib.mkOption {
      type = lib.types.enum [
        "privileged"
        "baseline"
        "restricted"
      ];
      default = "baseline";
      description = "Pod Security Standards level enforced across every namespace in the virtual cluster (`policies.podSecurityStandard`) and checked before vCluster creates pods on the host. Because virtual-cluster pods run directly on host nodes, `\"privileged\"` lets workloads inside the virtual cluster run privileged pods such as node agents. Setting `\"privileged\"` requires `instances.<namespace>.<name>.approve.createdPods.privileged = true`, which sets the host namespace's Pod Security level (`pod-security.kubernetes.io/enforce`) to `\"privileged\"`.";
    };

    store = lib.mkOption {
      type = lib.types.enum [
        "sqlite"
        "etcd"
      ];
      default = "sqlite";
      description = "Control-plane state store. `\"sqlite\"` runs one control-plane replica with embedded SQLite and requires availability `\"none\"`. `\"etcd\"` deploys three control-plane replicas backed by a three-member etcd cluster and requires availability `\"pod\"`, `\"node\"`, or `\"zone\"`. Choose this option when creating the virtual cluster and do not change it later: vCluster does not migrate data between stores.";
    };

    storage = {
      size = lib.mkOption {
        type = kix.types.quantity;
        default = "5Gi";
        description = "Persistent volume size requested for the SQLite data volume (when `store` is `\"sqlite\"`) or for each etcd member's data volume (when `store` is `\"etcd\"`).";
      };
      storageClassName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "StorageClass name for the control-plane store volumes. When `null`, Kix uses the `storageClasses` dependency if one is bound, or the host cluster's default StorageClass otherwise.";
      };
    };

    syncStorageClasses = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Sync the host cluster's `StorageClass` resources into the virtual cluster (`sync.fromHost.storageClasses.enabled`) so workloads inside can request a specific `storageClassName`. `PersistentVolumeClaim` resources that omit `storageClassName` use the host cluster's default StorageClass whether this is enabled or not.";
    };

    syncNodes = {
      enabled = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Sync real host `Node` objects, including their labels and taints, into the virtual cluster (`sync.fromHost.nodes.enabled`) so workloads such as DaemonSets can target nodes with `nodeSelector`. When `false`, the virtual cluster exposes only the nodes currently running its pods, using synthetic node addresses.";
      };
      selector = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          "topology.kubernetes.io/zone" = "a";
        };
        description = "Node labels selecting which host nodes to sync (`sync.fromHost.nodes.selector.labels`). When empty, vCluster syncs every host node. Setting a non-empty selector also schedules all virtual-cluster pods, including CoreDNS, onto matching host nodes; pods that cannot schedule there stay `Pending`.";
      };
    };

    replicateServices.fromHost = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            from = lib.mkOption {
              type = namespacedName;
              example = "storage/object-store";
              description = "Host Service to expose, written as `<namespace>/<name>`.";
            };
            to = lib.mkOption {
              type = namespacedName;
              example = "default/object-store";
              description = "Service to create inside the virtual cluster, written as `<namespace>/<name>`.";
            };
          };
        }
      );
      default = [ ];
      description = "Host Services to mirror into the virtual cluster (`networking.replicateServices.fromHost`). If network policy enforcement is enabled on the host cluster, add a host network policy to allow traffic between virtual-cluster pods and the backing host workloads.";
    };

    resources = kix.options.resources {
      # The chart's values for the control-plane container. The chart sets
      # no CPU limit.
      requests = {
        cpu = "200m";
        memory = "256Mi";
        ephemeral-storage = "1Gi";
      };
      limits = {
        memory = "4Gi";
        ephemeral-storage = "10Gi";
      };
    };

    etcd = {
      image = kix.options.image {
        repository = "registry.k8s.io/etcd";
        tag = "3.6.16-0";
        digest = "sha256:b29d816b546a1966fe7034a33b34e231fa98c47ce4d2883f70b0555020b22132";
        description = "etcd container image used when `store` is `\"etcd\"` (defaults to the upstream vCluster ${release} Helm chart version).";
      };
      resources = kix.options.resources {
        # The chart's requests. The chart sets no limits. The memory limit
        # leaves 1 GiB over the backend quota, which a full store maps into
        # memory.
        requests = {
          cpu = "20m";
          memory = "150Mi";
        };
        limits.memory = "${toString (etcdQuotaGi + 1)}Gi";
      };
    };

    affinity = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
          {
            topologyKey = "kubernetes.io/hostname";
            labelSelector.matchLabels = {
              "vcluster.loft.sh/managed-by" = "env-a";
              app = "database";
            };
          }
        ];
      };
      description = "Kubernetes `affinity` for the control-plane pods, on the host cluster. The pods of the virtual cluster run on the host with the labels they have inside, and with `vcluster.loft.sh/managed-by`. With the example, the control plane and the database of the virtual cluster never share a node, so losing one node stops only one of them: Kubernetes applies a required anti-affinity to the other pods too.";
    };

    apiServer.extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "--oidc-issuer-url=https://login.example.com"
        "--oidc-client-id=kubernetes"
        "--oidc-groups-claim=groups"
      ];
      description = "Extra command-line arguments for the virtual cluster's `kube-apiserver` (`controlPlane.distro.k8s.apiServer.extraArgs`), such as the `--oidc-*` arguments that let people sign in through an OpenID Connect provider. The API server must be able to reach that provider: if network policy enforcement is enabled on the host cluster, add a host network policy that allows it. With `store = \"etcd\"`, Kix sets `--etcd-servers` itself.";
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        sync.toHost.ingresses.enabled = true;
      };
      description = "Extra settings merged into vCluster's configuration (`config.yaml` in Secret `vc-config-<instance>`). Enabling supported `sync.toHost.*` or `sync.fromHost.*` features automatically adds the matching host RBAC rules. Kix stops evaluation if `settings` overrides an option managed by this package (such as `store`, `podSecurity`, `syncStorageClasses`, `syncNodes`, `replicateServices.fromHost`, image options, or kubeconfig export), enables an upstream Helm chart-only resource (`ResourceQuota`, `LimitRange`, `Ingress`, `TLSRoute`, `ServiceMonitor`, `PodDisruptionBudget`, or host `NetworkPolicy`), or enables custom resources, plugins, cross-namespace `ConfigMap`/`Secret` sync, or third-party integrations. Commercial vCluster features cause the open-source control-plane image to exit at startup.";
    };
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        storageClasses ? null,
        encryptionKey ? null,
        decryptionKey ? null,
        ...
      }:
      let
        ha = config.store == "etcd";

        # The keys for the Secrets in the store, as the folders they are
        # mounted in, and the order in which the API server tries them.
        encryptionKeys = lib.mapAttrs (arg: dep: {
          secret = kix.contracts.secret.helpers.use {
            inherit scope arg dep;
            keys = [ "key" ];
          };
          dir = "/encryption-keys/${arg}";
        }) (lib.filterAttrs (_: dep: dep != null) { inherit encryptionKey decryptionKey; });
        encrypted = encryptionKeys != { };
        encryptionFile = "/encryption/config.json";
        encryptionProviders =
          lib.optional (encryptionKey != null) encryptionKeys.encryptionKey.dir
          ++ lib.optional (encryptionKey == null) "identity"
          ++ lib.optional (decryptionKey != null) encryptionKeys.decryptionKey.dir
          ++ lib.optional (encryptionKey != null) "identity";
        encryptionFlag = "--encryption-provider-config";

        storageClassName = kix.storage.classNameFor config.storage.storageClassName storageClasses;

        inClusterEndpoint = self.service.out.url {
          port = 443;
          scheme = "https";
        };

        etcdMembers = map (i: "${name}-etcd-${toString i}") (lib.range 0 (replicas - 1));
        # One URL per member, through the headless Service, so the API
        # server's etcd client fails over from a hung member. vCluster's etcd
        # certificate covers `*.<instance>-etcd-headless.<namespace>.svc.<domain>`
        # (pkg/certs/ensure.go upstream).
        etcdServers = lib.concatMapStringsSep "," (
          m: "https://${m}.${self.etcdHeadless.out.fqdn}:2379"
        ) etcdMembers;

        owned = {
          experimental.syncSettings.setOwner = false;
          telemetry.enabled = false;
          sync = {
            toHost = {
              networkPolicies.enabled = true;
              pods.useSecretsForSATokens = true;
            };
            fromHost = {
              storageClasses.enabled = if config.syncStorageClasses then "true" else "false";
              nodes = {
                inherit (config.syncNodes) enabled;
                selector = {
                  all = config.syncNodes.selector == { };
                  labels = config.syncNodes.selector;
                };
              };
            };
          };
          policies.podSecurityStandard = config.podSecurity;
          networking = {
            replicateServices.fromHost = config.replicateServices.fromHost;
            advanced.clusterDomain = clusterConfig.clusterDomain;
          };
          exportKubeConfig.server = inClusterEndpoint;
          controlPlane = {
            statefulSet.highAvailability.replicas = replicas;
            coredns.deployment.image = kix.image.ref config.coredns.image;
            # The init container runs `kubernetesImage`; the config names it
            # too, so the two agree.
            distro.k8s.image = {
              registry = builtins.head (lib.splitString "/" config.kubernetesImage.repository);
              repository = lib.concatStringsSep "/" (
                builtins.tail (lib.splitString "/" config.kubernetesImage.repository)
              );
              inherit (config.kubernetesImage) tag;
            };
            distro.k8s.apiServer.extraArgs =
              lib.optional ha "--etcd-servers=${etcdServers}"
              ++ lib.optional encrypted "${encryptionFlag}=${encryptionFile}"
              ++ config.apiServer.extraArgs;
          }
          // lib.optionalAttrs ha {
            backingStore.etcd.deploy = {
              enabled = true;
              statefulSet.highAvailability.replicas = replicas;
            };
          };
        };

        guarded = kix.mergeGuarded {
          inherit scope;
          locked = lockedPaths;
          option = "settings";
        } (lib.recursiveUpdate upstreamDefaults owned) config.settings;
        # vCluster's serving certificate names `<instance>.<namespace>` and
        # not the Service's full name, which `inClusterEndpoint` uses.
        sanPath = [
          "controlPlane"
          "proxy"
          "extraSANs"
        ];
        merged =
          lib.setAttrByPath sanPath (lib.unique ((at guarded sanPath) ++ [ self.service.out.fqdn ]))
          |> lib.recursiveUpdate guarded;

        refusals = builtins.filter (
          r: (if r.list or false then nonEmpty else isOn) (at merged (lib.splitString "." r.path))
        ) refused;

        # The store follows the `store` option and never the availability
        # level, so raising the level cannot move a live virtual cluster to
        # an empty store.
        storeProblems =
          lib.optional (!ha && replicas > 1) {
            option = "store";
            message = "`store = \"sqlite\"` supports only one control-plane replica (availability `\"none\"`), while availability `\"pod\"` or higher runs three replicas and requires `store = \"etcd\"`. Kix does not switch stores automatically, because vCluster does not migrate data from SQLite to etcd. Switching an existing virtual cluster starts an empty control plane that deletes its synced workloads on the host.";
            fix = "For a new virtual cluster, set `config.store = \"etcd\";`. For an existing SQLite virtual cluster, set `availability = \"none\";` on this instance.";
          }
          ++ lib.optional (ha && replicas == 1) {
            option = "store";
            message = "`store = \"etcd\"` deploys three etcd members and three control-plane replicas, which requires availability `\"pod\"`, `\"node\"`, or `\"zone\"`, while this instance has availability `\"none\"`.";
            fix = "Set `availability = \"pod\";` (or `\"node\"` or `\"zone\"`) on this instance. For a new single-replica virtual cluster, set `config.store = \"sqlite\";` instead (do not switch an existing `etcd` virtual cluster to `sqlite`, because vCluster does not migrate data between stores).";
          };

        # The API server takes the last of two equal flags, which would leave
        # the Secrets unencrypted without a word. It reads `_` in a flag's name
        # as `-`.
        flagName = arg: builtins.replaceStrings [ "_" ] [ "-" ] (builtins.head (lib.splitString "=" arg));
        encryptionProblems =
          lib.optional
            (encrypted && builtins.any (arg: flagName arg == encryptionFlag) config.apiServer.extraArgs)
            {
              option = "apiServer.extraArgs";
              message = "`apiServer.extraArgs` sets `${encryptionFlag}`, which this instance sets from `deps.encryptionKey` and `deps.decryptionKey`.";
              fix = "Remove `${encryptionFlag}` from `apiServer.extraArgs`, or remove both dependencies.";
            };

        rules = rbacRules {
          cfg = merged;
          k8sVersion = clusterConfig.k8sVersion or null;
        };
        roleRules = scope.rbac.grant rules.role;
        clusterRoleRules = scope.rbac.grant rules.cluster;

        subjects = [ self.serviceAccount ];

        controlPlaneLabels = upstreamLabels "vcluster";
        etcdLabels = upstreamLabels "vcluster-etcd";

        apiPorts = [
          {
            name = "https";
            port = 443;
            targetPort = apiPort;
            protocol = "TCP";
          }
          # The virtual nodes' kubelet endpoint is this Service, and the
          # control plane answers kubelet requests on its own port.
          {
            name = "kubelet";
            port = 10250;
            targetPort = apiPort;
            protocol = "TCP";
          }
        ];

        httpsProbe = path: {
          httpGet = {
            inherit path;
            port = apiPort;
            scheme = "HTTPS";
          };
        };

        fieldEnv = name: path: {
          inherit name;
          valueFrom.fieldRef.fieldPath = path;
        };

        # The chart's control-plane pod, for a StatefulSet on SQLite and a
        # Deployment on etcd.
        controlPlaneSpec = {
          inherit replicas;
          selector.matchLabels = componentLabels "control-plane";
          template = {
            metadata = {
              labels = controlPlaneLabels;
              annotations."checksum/config" = self.config.out.contentHash;
            };
            spec = lib.optionalAttrs (config.affinity != { }) { inherit (config) affinity; } // {
              serviceAccount = self.serviceAccount;
              # The chart's value.
              terminationGracePeriodSeconds = 15;
              # The control plane reads only the variables set below.
              enableServiceLinks = false;
              securityContext = {
                fsGroup = rootless.runAsGroup;
                seccompProfile.type = "RuntimeDefault";
              };
              initContainers = [
                {
                  name = "kubernetes";
                  image = kix.image.ref config.kubernetesImage;
                  imagePullPolicy = config.kubernetesImage.pullPolicy;
                  command = [ "cp" ];
                  args = [
                    "-r"
                    "/kubernetes/."
                    "/binaries/"
                  ];
                  # The chart's values.
                  resources = {
                    requests = {
                      cpu = "40m";
                      memory = "64Mi";
                    };
                    limits = {
                      cpu = "100m";
                      memory = "256Mi";
                    };
                  };
                  securityContext = containerSecurity;
                }
              ]
              ++ lib.optional encrypted {
                name = "encryption";
                image = kix.image.ref config.image;
                imagePullPolicy = config.image.pullPolicy;
                command = [
                  "/bin/sh"
                  "-c"
                  (builtins.readFile ./encryption.sh)
                  "encryption.sh"
                ];
                args = [ encryptionFile ] ++ encryptionProviders;
                resources = {
                  requests = {
                    cpu = "10m";
                    memory = "16Mi";
                  };
                  limits.memory = "64Mi";
                };
                securityContext = containerSecurity;
              };
              containers = [
                {
                  name = "syncer";
                  image = kix.image.ref config.image;
                  imagePullPolicy = config.image.pullPolicy;
                  env = [
                    {
                      name = "VCLUSTER_NAME";
                      value = name;
                    }
                    {
                      name = "LOFT_LOG_ENCODING";
                      value = "console";
                    }
                    (fieldEnv "POD_NAME" "metadata.name")
                    (fieldEnv "POD_IP" "status.podIP")
                    (fieldEnv "NODE_NAME" "spec.nodeName")
                    (fieldEnv "NODE_IP" "status.hostIP")
                  ];
                  ports = [ (kix.port "https" apiPort) ];
                  # The chart's probes, except that liveness leaves out the
                  # API server's store check, which `/healthz` includes
                  # (k8s.io/apiserver/pkg/server/options/etcd.go). A store
                  # outage then makes the replicas unready instead of
                  # restarting every one of them.
                  startupProbe = httpsProbe "/readyz" // {
                    periodSeconds = 6;
                    timeoutSeconds = 3;
                    failureThreshold = startupSeconds / 6;
                  };
                  livenessProbe = httpsProbe "/livez?exclude=etcd" // {
                    periodSeconds = 2;
                    timeoutSeconds = 3;
                    failureThreshold = 60;
                  };
                  readinessProbe = httpsProbe "/readyz" // {
                    periodSeconds = 2;
                    timeoutSeconds = 3;
                    failureThreshold = 60;
                  };
                  inherit (config) resources;
                  securityContext = containerSecurity;
                  volumeMounts = lib.optional (!ha) {
                    name = "data";
                    mountPath = "/data";
                  };
                }
              ];
            };
          };
        };

        controlPlaneMounts =
          kix.withMountsOn
            [
              "kubernetes"
              "syncer"
            ]
            [
              (kix.mount.emptyDir {
                name = "binaries";
                mountPath = "/binaries";
              })
            ];
        encryptionMounts = kix.withMountsOn "encryption" (
          lib.mapAttrsToList (
            arg: key:
            kix.mount.secret key.secret {
              name = lib.toLower arg;
              mountPath = key.dir;
              items = [
                {
                  key = "key";
                  path = "key";
                }
              ];
              readOnly = true;
            }
          ) encryptionKeys
        );
        encryptionConfigMounts =
          kix.withMountsOn
            [
              "encryption"
              "syncer"
            ]
            [
              (kix.mount.emptyDir {
                name = "encryption";
                mountPath = builtins.dirOf encryptionFile;
                medium = "Memory";
                sizeLimit = "1Mi";
              })
            ];
        syncerMounts = kix.withMountsOn "syncer" (
          [
            (kix.mount.secret self.config {
              name = "vcluster-config";
              mountPath = "/var/lib/vcluster";
              readOnly = true;
            })
            (kix.mount.emptyDir {
              name = "certs";
              mountPath = "/pki";
            })
            (kix.mount.emptyDir {
              name = "helm-cache";
              mountPath = "/.cache/helm";
            })
            (kix.mount.emptyDir {
              name = "tmp";
              mountPath = "/tmp";
            })
          ]
          # On etcd, /data holds only scratch.
          ++ lib.optional ha (
            kix.mount.emptyDir {
              name = "data";
              mountPath = "/data";
            }
          )
        );

        volumeClaim = {
          metadata.name = "data";
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = config.storage.size;
          }
          // lib.optionalAttrs (storageClassName != null) { inherit storageClassName; };
        };

        etcdPeerUrl = m: "https://${m}.${self.etcdHeadless.out.fqdn}:2380";
      in
      if refusals != [ ] || storeProblems != [ ] || encryptionProblems != [ ] then
        scope.fail (
          storeProblems
          ++ encryptionProblems
          ++ map (r: {
            option = "settings.${r.path}";
            message = "`settings.${r.path}` is not supported because ${r.reason}.";
            fix = "Remove `${r.path}` from `settings`.";
          }) refusals
        )
      else
        {
          serviceAccount = scope.mkResource {
            apiVersion = "v1";
            kind = "ServiceAccount";
            name = "vc-${name}";
          };

          # Tenant pods on the host run as this account, with no token of
          # their own: vCluster mounts the tenant's virtual tokens instead.
          workloadServiceAccount = scope.mkResource {
            apiVersion = "v1";
            kind = "ServiceAccount";
            name = "vc-workload-${name}";
            extra.automountServiceAccountToken = false;
          };

          role = scope.rbac.mkRoleSet scope {
            inherit subjects;
            roles."vc-${name}" = roleRules;
          };

          # Cluster-scoped, so the name carries the namespace, as the chart's
          # does.
          clusterRole =
            if clusterRoleRules == [ ] then
              { }
            else
              scope.rbac.mkClusterRoleSet scope {
                inherit subjects;
                roles."vc-${name}-v-${ns}" = clusterRoleRules;
              };

          config = scope.mkSecret {
            name = "vc-config-${name}";
            meta.classification = "configuration";
            stringData."config.yaml" = builtins.toJSON merged;
          };

          # The syncer looks up its own Service at start and exits without
          # it, so the Service selects with `rawSelector` and does not wait
          # for the control plane.
          service = scope.mkResource {
            apiVersion = "v1";
            kind = "Service";
            inherit name;
            labels = {
              "app.kubernetes.io/component" = "api";
              "vcluster.loft.sh/service" = "true";
            };
            spec = {
              type = "ClusterIP";
              selector = self.controlPlane.rawSelector;
              ports = apiPorts;
            };
            accept = [
              {
                rule = "architecture.serviceSelectorFromWorkload";
                reason = "The vCluster 0.38.1 control plane looks up this Service on startup and exits if it does not exist yet, so Kix must create the Service before the control plane rather than deriving its selector from the workload.";
              }
            ];
          };

          headlessService =
            if ha then
              null
            else
              scope.mkResource {
                apiVersion = "v1";
                kind = "Service";
                name = "${name}-headless";
                labels."app.kubernetes.io/component" = "api-headless";
                spec = {
                  clusterIP = "None";
                  publishNotReadyAddresses = true;
                  selector = self.controlPlane.rawSelector;
                  ports = [ (builtins.head apiPorts) ];
                };
                accept = [
                  {
                    rule = "architecture.serviceSelectorFromWorkload";
                    reason = "The vCluster 0.38.1 control-plane StatefulSet references this headless Service, so deriving the Service selector from the StatefulSet would create a circular dependency.";
                  }
                ];
              };

          controlPlane =
            (
              if ha then
                {
                  inherit name;
                  spec =
                    controlPlaneSpec
                    // {
                      # A replica may take the whole start probe window.
                      progressDeadlineSeconds = startupSeconds + 60;
                    }
                    # The chart's strategy for a stateless control plane, at
                    # `pod`. At `node` and `zone` each node or zone holds one
                    # replica, so a surge pod would have nowhere to run, and
                    # Kix's default strategy replaces one pod at a time.
                    // lib.optionalAttrs (!kix.availability.atLeast "node" availability) {
                      strategy = {
                        type = "RollingUpdate";
                        rollingUpdate = {
                          maxSurge = 1;
                          maxUnavailable = 1;
                        };
                      };
                    };
                }
              else
                {
                  inherit name;
                  spec = controlPlaneSpec // {
                    headlessService = self.headlessService;
                    podManagementPolicy = "Parallel";
                    persistentVolumeClaimRetentionPolicy.whenDeleted = "Retain";
                    volumeClaimTemplates = [ volumeClaim ];
                  };
                }
            )
            // {
              requires = [
                self.service
                self.workloadServiceAccount
              ]
              ++ builtins.attrValues self.role
              ++ builtins.attrValues self.clusterRole;
              accept = [
                {
                  rule = "reliability.hasCpuLimit";
                  container = "syncer";
                  reason = "Matches the upstream vCluster 0.38.1 Helm chart, which sets memory and ephemeral-storage limits on the control plane without a default CPU limit; set `config.resources.limits.cpu` to add one.";
                }
              ];
            }
            |> controlPlaneMounts
            |> syncerMounts
            |> (if encrypted then w: encryptionConfigMounts (encryptionMounts w) else lib.id)
            |> (if ha then scope.mkDeployment else scope.mkStatefulSet);

          etcdServiceAccount =
            if ha then
              scope.mkResource {
                apiVersion = "v1";
                kind = "ServiceAccount";
                name = "${name}-etcd";
                extra.automountServiceAccountToken = false;
              }
            else
              null;

          # Members find each other through this Service before they are
          # ready. vCluster's certificates name it, so its name is fixed.
          etcdHeadless =
            if ha then
              scope.mkResource {
                apiVersion = "v1";
                kind = "Service";
                name = "${name}-etcd-headless";
                labels."app.kubernetes.io/component" = "etcd-headless";
                spec = {
                  clusterIP = "None";
                  publishNotReadyAddresses = true;
                  selector = self.etcd.rawSelector;
                  ports = [
                    {
                      name = "etcd";
                      port = 2379;
                      targetPort = 2379;
                      protocol = "TCP";
                    }
                    {
                      name = "peer";
                      port = 2380;
                      targetPort = 2380;
                      protocol = "TCP";
                    }
                  ];
                };
                accept = [
                  {
                    rule = "architecture.serviceSelectorFromWorkload";
                    reason = "The vCluster 0.38.1 etcd StatefulSet references this headless Service, so deriving the Service selector from the StatefulSet would create a circular dependency.";
                  }
                ];
              }
            else
              null;

          # The syncer's own etcd client dials `<instance>-etcd:2379`
          # (pkg/etcd/client.go upstream).
          etcdService =
            if ha then
              self.etcd
              |> kix.service.fromWorkload {
                name = "${name}-etcd";
                labels."app.kubernetes.io/component" = "etcd";
                ports = [
                  {
                    name = "etcd";
                    port = 2379;
                    targetPort = 2379;
                    protocol = "TCP";
                  }
                ];
              }
              |> scope.mkResource
            else
              null;

          # The chart's etcd. Its certificates are in the Secret
          # `<instance>-certs`, which the control plane writes when it starts,
          # so the members start after the control plane and the control
          # plane does not wait for them.
          etcd =
            if ha then
              scope.mkStatefulSet {
                name = "${name}-etcd";
                spec = {
                  headlessService = self.etcdHeadless;
                  inherit replicas;
                  # Members must start together to form the initial cluster.
                  podManagementPolicy = "Parallel";
                  persistentVolumeClaimRetentionPolicy.whenDeleted = "Retain";
                  selector.matchLabels = componentLabels "etcd";
                  template = {
                    metadata.labels = etcdLabels;
                    spec = {
                      serviceAccount = self.etcdServiceAccount;
                      automountServiceAccountToken = false;
                      enableServiceLinks = false;
                      # The chart's value.
                      terminationGracePeriodSeconds = 10;
                      securityContext = {
                        fsGroup = rootless.runAsGroup;
                        seccompProfile.type = "RuntimeDefault";
                      };
                      containers = [
                        {
                          name = "etcd";
                          image = kix.image.ref config.etcd.image;
                          imagePullPolicy = config.etcd.image.pullPolicy;
                          command = [
                            "etcd"
                            "--cert-file=/run/config/pki/etcd-server.crt"
                            "--client-cert-auth=true"
                            "--data-dir=/var/lib/etcd"
                            "--advertise-client-urls=https://$(NAME).${self.etcdHeadless.out.fqdn}:2379"
                            "--initial-advertise-peer-urls=https://$(NAME).${self.etcdHeadless.out.fqdn}:2380"
                            "--initial-cluster=${lib.concatMapStringsSep "," (m: "${m}=${etcdPeerUrl m}") etcdMembers}"
                            "--initial-cluster-token=${name}"
                            "--initial-cluster-state=new"
                            "--listen-client-urls=https://0.0.0.0:2379"
                            "--listen-metrics-urls=http://0.0.0.0:2381"
                            "--listen-peer-urls=https://0.0.0.0:2380"
                            "--key-file=/run/config/pki/etcd-server.key"
                            "--name=$(NAME)"
                            "--peer-cert-file=/run/config/pki/etcd-peer.crt"
                            "--peer-client-cert-auth=true"
                            "--peer-key-file=/run/config/pki/etcd-peer.key"
                            "--peer-trusted-ca-file=/run/config/pki/etcd-ca.crt"
                            "--snapshot-count=10000"
                            "--trusted-ca-file=/run/config/pki/etcd-ca.crt"
                          ];
                          env = [ (fieldEnv "NAME" "metadata.name") ];
                          ports = [
                            (kix.port "etcd" 2379)
                            (kix.port "peer" 2380)
                            (kix.port "metrics" 2381)
                          ];
                          # The chart's probes, and a readiness probe the chart
                          # lacks, so a member that stops answering leaves the
                          # Service.
                          startupProbe = {
                            httpGet = {
                              path = "/readyz";
                              port = 2381;
                            };
                            initialDelaySeconds = 10;
                            periodSeconds = 10;
                            timeoutSeconds = 15;
                            failureThreshold = 24;
                          };
                          livenessProbe = {
                            httpGet = {
                              path = "/livez";
                              port = 2381;
                            };
                            periodSeconds = 10;
                            timeoutSeconds = 15;
                            failureThreshold = 8;
                          };
                          readinessProbe = {
                            httpGet = {
                              path = "/readyz";
                              port = 2381;
                            };
                            periodSeconds = 5;
                            timeoutSeconds = 5;
                            failureThreshold = 3;
                          };
                          resources = config.etcd.resources;
                          securityContext = containerSecurity;
                          volumeMounts = [
                            {
                              name = "data";
                              mountPath = "/var/lib/etcd";
                            }
                            {
                              name = "certs";
                              mountPath = "/run/config/pki";
                              readOnly = true;
                            }
                          ];
                        }
                      ];
                      volumes = [
                        {
                          name = "certs";
                          # The deploy waits for the Secret to exist before it
                          # applies the members.
                          secret.secretName = kix.untrackedRef {
                            name = "${name}-certs";
                            kind = "Secret";
                          };
                        }
                      ];
                    };
                  };
                  volumeClaimTemplates = [ volumeClaim ];
                };
                accept = [
                  {
                    rule = "reliability.hasCpuLimit";
                    container = "etcd";
                    reason = "Matches the upstream vCluster 0.38.1 Helm chart, which sets no default CPU limit on etcd; set `config.etcd.resources.limits.cpu` to add one.";
                  }
                ];
              }
            else
              null;

          # vCluster creates the tenant pods on the host, so the graph
          # derives no policy for them. These policies open the paths every
          # virtual cluster needs: tenant pods to their CoreDNS and to their
          # API server, CoreDNS to the node's resolver, and the API server to
          # tenant pods, for admission webhooks and the API server's proxy.
          # Traffic between tenant pods is left to the NetworkPolicies the
          # tenant writes inside, which vCluster copies to the host.
          plumbing =
            let
              netpol = scope.networkPolicyEnforcer.netpol;
              cpSelector = componentLabels "control-plane";
              ports = protocols: port: map (protocol: { inherit port protocol; }) protocols;
              dnsPorts = ports [
                "UDP"
                "TCP"
              ] dnsPort;
              dnsPorts53 = ports [
                "UDP"
                "TCP"
              ] 53;
              apiPorts' = ports [ "TCP" ] apiPort;
              policy =
                args:
                kix.operandPolicy (
                  {
                    inherit scope;
                    operandOf = self.controlPlane;
                  }
                  // args
                );
            in
            {
              tenants = policy {
                name = "${name}-tenants";
                selector = tenantLabels;
                egress = [
                  (netpol.mkServiceEgressRule {
                    selector = dnsHostLabels;
                    namespace = ns;
                    sourceNamespace = ns;
                    ports = dnsPorts;
                  })
                  (netpol.mkServiceEgressRule {
                    selector = cpSelector;
                    namespace = ns;
                    sourceNamespace = ns;
                    ports = apiPorts';
                  })
                ];
                ingress = [
                  (netpol.mkCallerIngressRule {
                    callerSelector = cpSelector;
                    callerNamespace = ns;
                    ports = [ ];
                  })
                ];
              };
              dns = policy {
                name = "${name}-coredns";
                selector = dnsHostLabels;
                # vCluster runs CoreDNS with `dnsPolicy: Default` and
                # `forward . /etc/resolv.conf`, so names outside the virtual
                # cluster go to the node's resolver, not to the host's
                # cluster DNS. The coredns package grants the same peers.
                intents.egress = [
                  {
                    to = "world";
                    entities = [
                      "world"
                      "host"
                      "remote-node"
                    ];
                    ports = dnsPorts53;
                  }
                ];
                ingress = [
                  (netpol.mkCallerIngressRule {
                    callerSelector = tenantLabels;
                    callerNamespace = ns;
                    ports = dnsPorts;
                  })
                ];
              };
              controlPlane = policy {
                name = "${name}-control-plane-tenants";
                # The control plane's pods have a template in the build.
                operandOf = null;
                selector = cpSelector;
                egress = [
                  (netpol.mkServiceEgressRule {
                    selector = tenantLabels;
                    namespace = ns;
                    sourceNamespace = ns;
                    ports = [ ];
                  })
                ];
                ingress = [
                  (netpol.mkCallerIngressRule {
                    callerSelector = tenantLabels;
                    callerNamespace = ns;
                    ports = apiPorts';
                  })
                ];
              };
            };

          # vCluster writes this kubeconfig when the control plane starts.
          kubeconfig = scope.mkSecretRef {
            name = "vc-${name}";
            keys = [ "config" ];
            requires = [ self.controlPlane ];
          };

          # vCluster creates the tenants' pods in the instance's namespace,
          # where the host enforces its own Pod Security level on them.
          tenantPods = scope.createdPods {
            needs =
              {
                privileged = {
                  privileged = "vCluster syncs pods from the virtual cluster into this host namespace, and config.podSecurity = \"privileged\" allows privileged pods on host nodes.";
                };
                baseline = {
                  runAsRoot = "vCluster syncs tenant pods into this host namespace, and config.podSecurity = \"baseline\" allows root pods while \"restricted\" requires non-root pods.";
                };
                restricted = { };
              }
              .${config.podSecurity};
          };

          root = {
            resource = self.service;
            requires = [
              self.controlPlane
              self.headlessService
              self.etcd
              self.etcdService
              self.kubeconfig
            ]
            ++ builtins.attrValues self.plumbing;
            out =
              kix.contracts.experimental.cluster.check scope {
                inherit inClusterEndpoint;
                credentials = self.kubeconfig;
                facts = {
                  kubernetesVersion = kix.image.version config.kubernetesImage;
                  inherit (clusterConfig) clusterDomain;
                  storageClassSync = config.syncStorageClasses;
                  networkPolicySync = true;
                  inherit (config) podSecurity;
                  dns = {
                    podLabels = dnsLabels;
                    port = dnsPort;
                  };
                  apiServerPort = apiPort;
                };
              }
              // {
                version = kix.image.version config.image;
              };
          };
        }
    )
  ];
}
