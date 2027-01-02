# Tests for kix/packages/experimental/vcluster and the cluster contract it
# provides (kix/contracts/experimental/cluster.nix): the settings the
# package owns in vCluster's config file, the three-replica control plane on
# etcd at `zone`, the contract fields, the refusal of an overridden locked
# setting, two same-named instances in two namespaces, the labels that keep
# tenant pods out of the package's selectors, the network policies for
# the paths every virtual cluster needs, the default RBAC, the etcd flags,
# the `store` option's refusals, and the namespace's Pod Security level.

{
  lib,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  multiZone,
  netpolOn,
  ...
}:

let
  vclusterPackage = import ../../../packages/experimental/vcluster;

  vclusterCluster =
    {
      config ? { },
      extra ? { },
    }:
    mkCluster [
      (lib.recursiveUpdate {
        cluster.availability.default = "none";
        instances.vc-env-a.env-a = {
          package = vclusterPackage;
          inherit config;
        };
      } extra)
    ];

  atLevel =
    level: config:
    vclusterCluster {
      inherit config;
      extra = lib.recursiveUpdate multiZone { cluster.availability.default = level; };
    };

  zone = atLevel "zone" { store = "etcd"; };

  configOf =
    cluster:
    builtins.fromJSON
      (byName "vc-config-env-a" (ofKind "Secret" (manifests cluster))).stringData."config.yaml";

  outOf = cluster: cluster.instances.vc-env-a.env-a.raw.root.out;

  plain = builtins.unsafeDiscardStringContext;
in
{
  # The settings the package owns reach the config file, over upstream's
  # defaults, which are still there.
  vcluster-config-locks-owned-settings =
    let
      c = configOf (vclusterCluster { });
    in
    (
      c.experimental.syncSettings.setOwner == false
      && c.telemetry.enabled == false
      && c.sync.toHost.networkPolicies.enabled == true
      && c.sync.toHost.pods.useSecretsForSATokens == true
      && c.policies.podSecurityStandard == "baseline"
      && c.sync.fromHost.storageClasses.enabled == "true"
      && c.sync.fromHost.nodes.enabled == false
      && c.exportKubeConfig.server == "https://env-a.vc-env-a.svc.cluster.local:443"
      && c.controlPlane.proxy.extraSANs == [ "env-a.vc-env-a.svc.cluster.local" ]
      && c.networking.advanced.clusterDomain == "cluster.local"
      && c.controlPlane.statefulSet.highAvailability.replicas == 1
      && c.controlPlane.backingStore.etcd.deploy.enabled == false
      # An upstream default the package does not touch.
      && c.controlPlane.proxy.port == 8443
    )
    || throw "vcluster: config.yaml gives ${builtins.toJSON c}";

  # At `none`, one control-plane replica in a StatefulSet that keeps its
  # SQLite claim on delete, and no etcd.
  vcluster-none-is-one-statefulset =
    let
      ms = manifests (vclusterCluster { });
      sts = byName "env-a" (ofKind "StatefulSet" ms);
    in
    (
      sts.spec.replicas == 1
      && sts.spec.persistentVolumeClaimRetentionPolicy.whenDeleted == "Retain"
      && map (t: t.metadata.name) sts.spec.volumeClaimTemplates == [ "data" ]
      && byName "env-a-etcd" (ofKind "StatefulSet" ms) == null
      && ofKind "Deployment" ms == [ ]
    )
    || throw "vcluster: at none the StatefulSet is ${builtins.toJSON sts.spec}";

  # At `zone`, three control-plane replicas in a Deployment, three etcd
  # members, and an API server that lists the three members one by one. The
  # availability plugin gives both workloads a disruption budget.
  vcluster-zone-is-three-on-etcd =
    let
      ms = manifests zone;
      c = configOf zone;
      deployment = byName "env-a" (ofKind "Deployment" ms);
      etcd = byName "env-a-etcd" (ofKind "StatefulSet" ms);
      headless = "env-a-etcd-headless.vc-env-a.svc.cluster.local";
      servers = map (i: "https://env-a-etcd-${toString i}.${headless}:2379") [
        0
        1
        2
      ];
      pdbs = ofKind "PodDisruptionBudget" ms;
      budgetFor =
        workload: builtins.any (p: p.spec.selector.matchLabels == workload.spec.selector.matchLabels) pdbs;
    in
    (
      deployment.spec.replicas == 3
      && etcd.spec.replicas == 3
      && ofKind "StatefulSet" ms == [ etcd ]
      && c.controlPlane.statefulSet.highAvailability.replicas == 3
      && c.controlPlane.backingStore.etcd.deploy.enabled
      &&
        c.controlPlane.distro.k8s.apiServer.extraArgs == [
          "--etcd-servers=${lib.concatStringsSep "," servers}"
        ]
      && budgetFor deployment
      && budgetFor etcd
    )
    || throw "vcluster: at zone the config is ${builtins.toJSON c.controlPlane}";

  # The contract fields: the endpoint, the kubeconfig Secret vCluster
  # writes, and the facts the inner flavor reads.
  vcluster-out-passes-cluster-contract =
    let
      out = outOf (vclusterCluster {
        config.podSecurity = "restricted";
      });
    in
    (
      plain out.inClusterEndpoint == "https://env-a.vc-env-a.svc.cluster.local:443"
      && plain out.credentials.out.name == "vc-env-a"
      && out.credentials.out.keys == [ "config" ]
      &&
        out.facts == {
          kubernetesVersion = "1.36.8";
          clusterDomain = "cluster.local";
          storageClassSync = true;
          networkPolicySync = true;
          podSecurity = "restricted";
          dns = {
            podLabels."k8s-app" = "vcluster-kube-dns";
            port = 1053;
          };
          apiServerPort = 8443;
        }
      && out.version == "0.38.1"
      && kixlib.contracts.experimental.cluster.problems out == [ ]
    )
    || throw "vcluster: out gives ${builtins.toJSON (removeAttrs out [ "credentials" ])}";

  # The contract refuses an `out` without the kubeconfig, with a plain
  # http endpoint, and with facts whose DNS labels are not strings.
  vcluster-cluster-contract-refuses-bad-out =
    let
      good = outOf (vclusterCluster { });
      problems = kixlib.contracts.experimental.cluster.problems {
        inClusterEndpoint = "http://example:80";
        facts = good.facts // {
          dns = good.facts.dns // {
            podLabels."k8s-app" = 1;
          };
        };
      };
    in
    (
      builtins.length problems == 3
      && builtins.any (lib.hasPrefix "credentials is missing") problems
      && builtins.any (lib.hasPrefix "inClusterEndpoint is not") problems
      && builtins.any (lib.hasPrefix "facts is not") problems
    )
    || throw "vcluster: the contract gives ${builtins.toJSON problems}";

  # Overriding a locked setting fails; the same cluster with an unlocked
  # setting builds and carries it.
  vcluster-settings-refuses-locked-key =
    let
      unlocked = vclusterCluster {
        config.settings.sync.toHost.ingresses.enabled = true;
      };
      role = byName "vc-env-a" (ofKind "Role" (manifests unlocked));
    in
    (
      evalFails (vclusterCluster {
        config.settings.experimental.syncSettings.setOwner = true;
      })
      && (configOf unlocked).sync.toHost.ingresses.enabled
      && builtins.any (r: builtins.elem "ingresses" r.resources) role.rules
    )
    || throw "vcluster: the locked setOwner was accepted, or ingresses sync got no rule";

  # A setting only the chart reads fails; the control above builds.
  vcluster-settings-refuses-chart-only-key = evalFails (vclusterCluster {
    config.settings.policies.resourceQuota.enabled = true;
  });

  # Two instances named alike in two namespaces build, and their
  # cluster-scoped roles have different names.
  vcluster-two-namespaces =
    let
      ms = manifests (vclusterCluster {
        config.syncNodes.enabled = true;
        extra.instances.vc-env-b.env-a = {
          package = vclusterPackage;
          config.syncNodes.enabled = true;
        };
      });
      names = map (m: m.metadata.name) (ofKind "ClusterRole" ms);
    in
    (
      builtins.elem "vc-env-a-v-vc-env-a" names
      && builtins.elem "vc-env-a-v-vc-env-b" names
      && builtins.length (ofKind "StatefulSet" ms) == 2
    )
    || throw "vcluster: two namespaces give ClusterRoles ${builtins.toJSON names}";

  # Locked and refused paths beyond setOwner: the kubeconfig Secret's name,
  # the cluster domain, a list-valued refusal, and the API server's flags.
  # The same paths at their defaults build (the controls are the other tests).
  vcluster-settings-refuses-owned-paths =
    evalFails (vclusterCluster {
      config.settings.exportKubeConfig.secret.name = "other";
    })
    && evalFails (vclusterCluster {
      config.settings.networking.advanced.clusterDomain = "example.internal";
    })
    && evalFails (vclusterCluster {
      config.settings.sync.toHost.customResources."widgets.example.com".enabled = true;
    })
    && evalFails (vclusterCluster {
      config.settings.controlPlane.distro.k8s.image.tag = "v1.35.0";
    })
    && evalFails (vclusterCluster {
      config.settings.controlPlane.distro.k8s.apiServer.extraArgs = [ "--v=4" ];
    });

  # The API server gets the caller's arguments on either store, after the
  # etcd members with store `etcd`.
  vcluster-api-server-extra-args =
    let
      argsOf = cluster: (configOf cluster).controlPlane.distro.k8s.apiServer.extraArgs;
      apiServer.extraArgs = [ "--oidc-client-id=kubernetes" ];
      etcd = argsOf (
        atLevel "zone" {
          inherit apiServer;
          store = "etcd";
        }
      );
    in
    argsOf (vclusterCluster { }) == [ ]
    &&
      argsOf (vclusterCluster {
        config = { inherit apiServer; };
      }) == apiServer.extraArgs
    && lib.length etcd == 2
    && lib.hasPrefix "--etcd-servers=" (lib.head etcd)
    && lib.last etcd == "--oidc-client-id=kubernetes";

  # `affinity` reaches the control plane's pods in both shapes, and only them.
  vcluster-affinity =
    let
      affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
        {
          topologyKey = "kubernetes.io/hostname";
          labelSelector.matchLabels.app = "database";
        }
      ];
      affinityOf =
        kind: name: cluster:
        (byName name (ofKind kind (manifests cluster))).spec.template.spec.affinity or null;
      one = vclusterCluster { config = { inherit affinity; }; };
      three = atLevel "zone" {
        store = "etcd";
        inherit affinity;
      };
    in
    affinityOf "StatefulSet" "env-a" one == affinity
    && affinityOf "Deployment" "env-a" three == affinity
    && affinityOf "StatefulSet" "env-a-etcd" three == null
    && affinityOf "StatefulSet" "env-a" (vclusterCluster { }) == null;

  # With a key, an init container writes the API server's encryption
  # configuration and only it mounts the key. The first provider encrypts:
  # the key of `encryptionKey`, or none when there is only a `decryptionKey`.
  # Without a key nothing of this renders. The flag cannot be replaced.
  vcluster-encryption =
    let
      keySecret = value: {
        package = import ../../../packages/stable/secret;
        config.stringData.key = value;
      };
      withKeys =
        level: config: deps:
        atLevelWith level config {
          instances.vc-env-a = {
            new-key = keySecret "bmV3";
            old-key = keySecret "b2xk";
          };
        } deps;
      atLevelWith =
        level: config: extra: deps:
        mkCluster [
          multiZone
          { cluster.availability.default = lib.mkForce level; }
          (
            { ref, ... }:
            lib.recursiveUpdate extra {
              instances.vc-env-a.env-a = {
                package = vclusterPackage;
                inherit config;
                deps = lib.mapAttrs (_: n: ref.vc-env-a.${n}) deps;
              };
            }
          )
        ];
      podOf =
        cluster:
        let
          ms = manifests cluster;
          workload = byName "env-a" (ofKind "StatefulSet" ms ++ ofKind "Deployment" ms);
        in
        workload.spec.template.spec;
      argsOf = cluster: (configOf cluster).controlPlane.distro.k8s.apiServer.extraArgs;
      initOf = cluster: byContainer "encryption" (podOf cluster).initContainers;
      byContainer = n: cs: lib.findFirst (c: c.name == n) null cs;
      mountsOf = c: map (m: m.mountPath) c.volumeMounts;
      # What follows the output file: the providers, in order.
      providersOf = cluster: lib.tail (initOf cluster).args;
      flag = "--encryption-provider-config=/encryption/config.json";
      new = withKeys "none" { } { encryptionKey = "new-key"; };
      change = withKeys "zone" { store = "etcd"; } {
        encryptionKey = "new-key";
        decryptionKey = "old-key";
      };
      readOnly = withKeys "none" { } { decryptionKey = "new-key"; };
      none = vclusterCluster { };
      withArgs =
        extraArgs: withKeys "none" { apiServer = { inherit extraArgs; }; } { encryptionKey = "new-key"; };
      got = {
        new = providersOf new;
        change = providersOf change;
        readOnly = providersOf readOnly;
      };
    in
    (
      got == {
        new = [
          "/encryption-keys/encryptionKey"
          "identity"
        ];
        change = [
          "/encryption-keys/encryptionKey"
          "/encryption-keys/decryptionKey"
          "identity"
        ];
        readOnly = [
          "identity"
          "/encryption-keys/decryptionKey"
        ];
      }
      && builtins.elem flag (argsOf new)
      && builtins.elem flag (argsOf change)
      && lib.hasPrefix "--etcd-servers=" (lib.head (argsOf change))
      && builtins.elem "/encryption-keys/encryptionKey" (mountsOf (initOf new))
      && builtins.elem "/encryption" (mountsOf (byContainer "syncer" (podOf new).containers))
      && !(lib.any (lib.hasPrefix "/encryption-keys") (
        mountsOf (byContainer "syncer" (podOf new).containers)
      ))
      && initOf none == null
      && argsOf none == [ ]
      # A Secret that does not have the key `key` stops the build.
      && evalFails (
        atLevelWith "none" { } {
          instances.vc-env-a.new-key = {
            package = import ../../../packages/stable/secret;
            config.stringData.other = "bmV3";
          };
        } { encryptionKey = "new-key"; }
      )
      && lib.all (args: evalFails (withArgs args)) [
        [ "--encryption-provider-config=/mine" ]
        [
          "--encryption-provider-config"
          "/mine"
        ]
        [ "--encryption_provider_config=/mine" ]
        [ "--encryption-provider_config=/mine" ]
      ]
      # Another flag that begins the same.
      && builtins.elem "--encryption-provider-config-automatic-reload=true" (
        argsOf (withArgs [ "--encryption-provider-config-automatic-reload=true" ])
      )
    )
    || throw "vcluster encryption: ${builtins.toJSON got}";

  # A node selector shows only the matching nodes; with none, every node.
  vcluster-sync-nodes-selector =
    let
      nodesOf =
        config:
        (configOf (vclusterCluster {
          inherit config;
        })).sync.fromHost.nodes;
      some = nodesOf {
        syncNodes = {
          enabled = true;
          selector.pool = "tenants";
        };
      };
      all = nodesOf { syncNodes.enabled = true; };
    in
    (
      some.enabled
      &&
        some.selector == {
          all = false;
          labels.pool = "tenants";
        }
      &&
        all.selector == {
          all = true;
          labels = { };
        }
    )
    || throw "vcluster: node sync renders ${builtins.toJSON { inherit some all; }}";

  # vCluster rewrites `release` on every pod it copies to the host, so a
  # selector with `release` matches no tenant pod. The control plane, its
  # Service, and etcd all select on it.
  vcluster-selectors-carry-release =
    let
      ms = manifests zone;
      deployment = byName "env-a" (ofKind "Deployment" ms);
      etcd = byName "env-a-etcd" (ofKind "StatefulSet" ms);
      service = byName "env-a" (ofKind "Service" ms);
      sts = byName "env-a" (ofKind "StatefulSet" (manifests (vclusterCluster { })));
    in
    (
      deployment.spec.selector.matchLabels.release or null == "env-a"
      && etcd.spec.selector.matchLabels.release or null == "env-a"
      && service.spec.selector.release or null == "env-a"
      && sts.spec.selector.matchLabels.release or null == "env-a"
      && deployment.spec.selector.matchLabels."app.kubernetes.io/component" == "control-plane"
    )
    || throw "vcluster: selectors are ${
      builtins.toJSON {
        deployment = deployment.spec.selector;
        etcd = etcd.spec.selector;
        service = service.spec.selector;
      }
    }";

  # Under an enforcer, tenant pods reach their CoreDNS on 1053 and their API
  # server on 8443, CoreDNS reaches the node's resolver, and the API server
  # reaches tenant pods. No rule lets tenant pods reach each other. Each
  # policy selects by labels vCluster sets. The control: without an
  # enforcer there are no such policies.
  vcluster-plumbing-policies =
    let
      policies = ofKind "CiliumNetworkPolicy" (
        manifests (vclusterCluster {
          extra = netpolOn;
        })
      );
      get = n: byName n policies;
      tenants = get "env-a-tenants";
      dns = get "env-a-coredns";
      cp = get "env-a-control-plane-tenants";
      tenantLabels."vcluster.loft.sh/managed-by" = "env-a";
      dnsLabels = tenantLabels // {
        "vcluster.loft.sh/namespace" = "kube-system";
        "k8s-app" = "vcluster-kube-dns";
      };
      cpLabels = cp.spec.endpointSelector.matchLabels;
      dnsPorts = [
        {
          port = 1053;
          protocol = "UDP";
        }
        {
          port = 1053;
          protocol = "TCP";
        }
      ];
      apiPorts = [
        {
          port = 8443;
          protocol = "TCP";
        }
      ];
      rulesTo =
        rules: selector: builtins.filter (r: (r.selector or r.callerSelector or null) == selector) rules;
      without = ofKind "CiliumNetworkPolicy" (manifests (vclusterCluster { }));
    in
    (
      tenants.spec.endpointSelector.matchLabels == tenantLabels
      && map (r: r.ports) (rulesTo tenants.spec.egress dnsLabels) == [ dnsPorts ]
      && map (r: r.ports) (rulesTo tenants.spec.egress cpLabels) == [ apiPorts ]
      && builtins.length tenants.spec.egress == 2
      && rulesTo tenants.spec.ingress tenantLabels == [ ]
      && map (r: r.ports) (rulesTo tenants.spec.ingress cpLabels) == [ [ ] ]
      && dns.spec.endpointSelector.matchLabels == dnsLabels
      &&
        map (r: {
          inherit (r) stubRule to entities;
          ports = map (p: p.port) r.ports;
        }) dns.spec.egress == [
          {
            stubRule = "intent-egress";
            to = "world";
            entities = [
              "world"
              "host"
              "remote-node"
            ];
            ports = [
              53
              53
            ];
          }
        ]
      && map (r: r.ports) (rulesTo dns.spec.ingress tenantLabels) == [ dnsPorts ]
      && cpLabels."app.kubernetes.io/component" == "control-plane"
      && cpLabels.release == "env-a"
      && map (r: r.ports) (rulesTo cp.spec.ingress tenantLabels) == [ apiPorts ]
      && map (r: r.ports) (rulesTo cp.spec.egress tenantLabels) == [ [ ] ]
      && builtins.all (n: byName n without == null) [
        "env-a-tenants"
        "env-a-coredns"
        "env-a-control-plane-tenants"
      ]
    )
    || throw "vcluster: plumbing policies are ${
      builtins.toJSON (
        map (p: {
          inherit (p.metadata) name;
          inherit (p) spec;
        }) policies
      )
    }";
  # Default RBAC: the Role holds the chart's base rules, Endpoints and
  # EndpointSlice sync (on in upstream's defaults), and NetworkPolicy sync,
  # which the package turns on. The ClusterRole holds one rule, read
  # on StorageClasses, because StorageClass sync is on by default and
  # vCluster's value for it is the string "true". With that sync off and no
  # node sync, there is no ClusterRole.
  vcluster-default-rbac =
    let
      ms = manifests (vclusterCluster { });
      role = byName "vc-env-a" (ofKind "Role" ms);
      clusterRole = byName "vc-env-a-v-vc-env-a" (ofKind "ClusterRole" ms);
      resourcesOf = rules: lib.sort (a: b: a < b) (lib.concatMap (r: r.resources) rules);
      noClusterRole = ofKind "ClusterRole" (
        manifests (vclusterCluster {
          config.syncStorageClasses = false;
        })
      );
    in
    (
      (configOf (vclusterCluster { })).sync.fromHost.storageClasses.enabled == "true"
      &&
        resourcesOf role.rules == [
          "configmaps"
          "deployments"
          "endpoints"
          "endpoints"
          "endpointslices"
          "events"
          "events"
          "leases"
          "networkpolicies"
          "persistentvolumeclaims"
          "pods"
          "pods/attach"
          "pods/ephemeralcontainers"
          "pods/exec"
          "pods/log"
          "pods/portforward"
          "pods/resize"
          "pods/status"
          "replicasets"
          "secrets"
          "services"
          "statefulsets"
        ]
      &&
        clusterRole.rules == [
          {
            apiGroups = [ "storage.k8s.io" ];
            resources = [ "storageclasses" ];
            verbs = [
              "get"
              "list"
              "watch"
            ];
          }
        ]
      && builtins.all (c: !(lib.hasPrefix "vc-env-a" c.metadata.name)) noClusterRole
    )
    || throw "vcluster: default RBAC is ${
      builtins.toJSON {
        role = role.rules;
        clusterRole = clusterRole.rules or null;
      }
    }";

  # A user's own extraSANs stay, and the Service's full name is added to
  # them, because the endpoint names it.
  vcluster-extra-sans-keep-service-name =
    let
      c = configOf (vclusterCluster {
        config.settings.controlPlane.proxy.extraSANs = [ "vc.example.com" ];
      });
    in
    c.controlPlane.proxy.extraSANs == [
      "vc.example.com"
      "env-a.vc-env-a.svc.cluster.local"
    ]
    || throw "vcluster: extraSANs are ${builtins.toJSON c.controlPlane.proxy.extraSANs}";

  # The etcd members find each other by their full names through the
  # headless Service, and read the certificates vCluster writes into
  # `<instance>-certs` from the mounted path.
  vcluster-etcd-flags =
    let
      etcd = byName "env-a-etcd" (ofKind "StatefulSet" (manifests zone));
      container = builtins.head etcd.spec.template.spec.containers;
      cmd = container.command;
      headless = "env-a-etcd-headless.vc-env-a.svc.cluster.local";
      peer = i: "env-a-etcd-${toString i}=https://env-a-etcd-${toString i}.${headless}:2380";
      certs = builtins.head (builtins.filter (v: v.name == "certs") etcd.spec.template.spec.volumes);
      mount = builtins.head (builtins.filter (m: m.name == "certs") container.volumeMounts);
    in
    (
      builtins.elem "--initial-cluster=${
        lib.concatMapStringsSep "," peer [
          0
          1
          2
        ]
      }" cmd
      && builtins.elem "--initial-cluster-state=new" cmd
      && builtins.elem "--advertise-client-urls=https://$(NAME).${headless}:2379" cmd
      && builtins.elem "--cert-file=/run/config/pki/etcd-server.crt" cmd
      && builtins.elem "--key-file=/run/config/pki/etcd-server.key" cmd
      && builtins.elem "--trusted-ca-file=/run/config/pki/etcd-ca.crt" cmd
      && builtins.elem "--peer-cert-file=/run/config/pki/etcd-peer.crt" cmd
      && builtins.elem "--peer-key-file=/run/config/pki/etcd-peer.key" cmd
      && builtins.elem "--peer-trusted-ca-file=/run/config/pki/etcd-ca.crt" cmd
      && mount.mountPath == "/run/config/pki"
      && certs.secret.secretName == "env-a-certs"
      && container.resources.limits.memory == "3Gi"
    )
    || throw "vcluster: etcd runs ${
      builtins.toJSON {
        inherit cmd;
        inherit (container) resources;
      }
    }";

  # At `pod`, as at `zone`, three control-plane replicas run on etcd, and
  # the Deployment's progress deadline covers the start probe's window.
  vcluster-pod-level-on-etcd =
    let
      ms = manifests (atLevel "pod" { store = "etcd"; });
      deployment = byName "env-a" (ofKind "Deployment" ms);
      syncer = builtins.head deployment.spec.template.spec.containers;
      startup = syncer.startupProbe;
    in
    (
      deployment.spec.replicas == 3
      && (byName "env-a-etcd" (ofKind "StatefulSet" ms)).spec.replicas == 3
      && deployment.spec.progressDeadlineSeconds >= startup.periodSeconds * startup.failureThreshold
      && syncer.livenessProbe.httpGet.path == "/livez?exclude=etcd"
    )
    || throw "vcluster: at pod the Deployment is ${builtins.toJSON deployment.spec}";

  # The store never follows the availability level. SQLite above `none`
  # and etcd at `none` both fail; the matching pairs build (the controls
  # are `zone` above and the default cluster).
  vcluster-store-refuses-mismatched-availability =
    evalFails (atLevel "zone" { })
    && evalFails (atLevel "pod" { store = "sqlite"; })
    && evalFails (vclusterCluster {
      config.store = "etcd";
    })
    && !(evalFails (atLevel "pod" { store = "etcd"; }))
    && !(evalFails (vclusterCluster {
      config.store = "sqlite";
    }));

  # The host namespace enforces `baseline` by default. A privileged virtual
  # cluster builds only with the cluster's approval, which sets the host
  # namespace to `privileged` and the virtual cluster's own level to match.
  vcluster-pod-security =
    let
      enforce =
        cluster:
        (byName "vc-env-a" (ofKind "Namespace" (manifests cluster)))
        .metadata.labels."pod-security.kubernetes.io/enforce" or null;
      privileged = vclusterCluster {
        config.podSecurity = "privileged";
        extra.instances.vc-env-a.env-a.approve.createdPods.privileged = true;
      };
    in
    (
      evalFails (vclusterCluster {
        config.podSecurity = "privileged";
      })
      && !(evalFails (vclusterCluster {
        config.podSecurity = "restricted";
      }))
      && enforce (vclusterCluster { }) == "baseline"
      && enforce privileged == "privileged"
      && (configOf privileged).policies.podSecurityStandard == "privileged"
      && (outOf privileged).facts.podSecurity == "privileged"
      # The approval is unused, and refused, when the tenants are not privileged.
      && evalFails (vclusterCluster {
        extra.instances.vc-env-a.env-a.approve.createdPods.privileged = true;
      })
    )
    || throw "vcluster: privileged tenants built wrongly";
}
