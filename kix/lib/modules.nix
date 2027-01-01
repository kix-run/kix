# NixOS module options consumed by buildCluster.

{ config, lib, ... }:
let
  versions = import ./core/version.nix { inherit lib; };
  errors = import ./core/error.nix { inherit lib; };
  avail = import ./core/availability.nix { inherit lib; };
  defaultLimits = import ./core/default-limits.nix;

  scorecardLevel = lib.types.enum [
    "off"
    "info"
    "warning"
    "error"
  ];

  isMoved = package: (package._type or "") == "kix-moved";
  isRemoved = package: (package._type or "") == "kix-removed";

  # The options of `instances.<ns>.<name>.approve`, and of its `createdPods`
  # when `created` is true. Each option names a control from the Pod
  # Security Standards (`eval/pod-security.nix`), plus `clusterAdmin`.
  approveOptions =
    created:
    let
      flag =
        description:
        lib.mkOption {
          type = lib.types.bool;
          default = false;
          inherit description;
        };
      list =
        type: description:
        lib.mkOption {
          type = lib.types.listOf type;
          default = [ ];
          inherit description;
        };
      # An absolute path with no `..` segment, so a prefix match cannot
      # leave the folder.
      hostFolder =
        lib.types.addCheck lib.types.str (
          p: lib.hasPrefix "/" p && !(builtins.elem ".." (lib.splitString "/" p))
        )
        // {
          description = "absolute path without `..`";
        };
    in
    {
      privileged = flag "Approve privileged containers.";
      hostNetwork = flag "Approve pods that share the node's network namespace.";
      hostPID = flag "Approve pods that share the node's process namespace.";
      hostIPC = flag "Approve pods that share the node's IPC namespace.";
      hostProcess = flag "Approve Windows HostProcess containers.";
      runAsRoot = flag "Approve containers that may run as root (UID 0).";
      allowPrivilegeEscalation = flag "Approve containers that set `allowPrivilegeEscalation = true`.";
      seccompProfile = flag "Approve the `Unconfined` seccomp profile.";
      appArmorProfile = flag "Approve the `Unconfined` AppArmor profile.";
      procMount = flag "Approve a `procMount` other than `Default`.";
      capabilities = list lib.types.str "Approve these Linux capabilities in `securityContext.capabilities.add`.";
      hostPorts = list lib.types.port "Approve these host ports.";
      sysctls = list lib.types.str "Approve sysctls outside the Pod Security `baseline` safe list.";
      seLinuxOptions = list lib.types.str "Approve SELinux options outside the `baseline` defaults: an SELinux type, `user:<user>`, or `role:<role>`.";
      volumeTypes = list lib.types.str "Approve volume types outside the Pod Security `restricted` set (such as `\"nfs\"`).";
      hostPath =
        list
          (lib.types.either hostFolder (
            lib.types.submodule {
              options = {
                path = lib.mkOption {
                  type = hostFolder;
                  description = "Path on the node. Approves this path and every path under it.";
                };
                write = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                  description = "Allow read-write mounts. When `false`, only read-only mounts pass.";
                };
              };
            }
          ))
          "Approve `hostPath` volumes at or under these node paths. Use a path string for read-only mounts, or `{ path = \"...\"; write = true; }` to allow read-write mounts.";
    }
    // lib.optionalAttrs (!created) {
      clusterAdmin = flag "Approve a ClusterRoleBinding to `cluster-admin`, or a ClusterRole that grants every verb on every resource in every API group.";
      createdPods = lib.mkOption {
        type = lib.types.submodule { options = approveOptions true; };
        default = { };
        description = ''
          Approve settings for pods that this instance creates at runtime (such
          as pods launched by an operator) and declares with
          `scope.createdPods`. Because Kix cannot inspect runtime pod specs at
          build time, it checks these approvals against the package's
          `scope.createdPods` declaration rather than rendered manifests.
        '';
      };
    };
in
{
  imports = [
    ./plugins/netpol/module.nix
    ./plugins/availability/module.nix
    ./plugins/custom-resource-metrics/module.nix
  ];

  options = {

    clusterLabels = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Labels injected into every resource.";
    };

    clusterDomain = lib.mkOption {
      type = lib.types.str;
      default = "cluster.local";
      description = "Kubernetes cluster DNS domain. Used to construct resource FQDNs (e.g. svc.cluster.local).";
    };

    cluster.domain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "example.com";
      description = ''
        Public base domain for exposed services. When a route's option set
        (`ingress`, or `<route>.ingress` for a named route) has no `host`,
        `kix.expose` derives `<name>.<domain>`, where `<name>` is the
        instance name, or `<instance>-<route>` for a named route. When null,
        it creates no Ingress or HTTPRoute.
      '';
    };

    cluster.podSecurity = lib.mkOption {
      type = lib.types.enum [
        "baseline"
        "restricted"
      ];
      default = "baseline";
      description = ''
        Minimum Pod Security Standards level enforced across the cluster
        (`"baseline"` or `"restricted"`). Any pod that uses settings beyond
        this level fails evaluation unless its instance approves each setting
        in `instances.<namespace>.<name>.approve`. Namespaces where Kix
        deploys packages default to this level (widened as needed by active
        instances' approvals), except `kube-system`, `kube-public`,
        `kube-node-lease`, and `networkPolicy.platformNamespaces`.
      '';
    };

    cluster.secrets.accept = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.listOf (
          lib.types.enum [
            "inline"
            "sops"
            "external"
            "controller"
            "configuration"
          ]
        )
      );
      default = null;
      example = [
        "sops"
        "external"
        "controller"
      ];
      description = ''
        Where a Secret's values may come from. Null accepts every source.
        When set, the `security.secretSourceAccepted` scorecard rule reports every
        key of a Secret whose source is not listed. `inline`: the value is
        written in the Nix expression, so it is in the Nix store and in
        every build. `sops`: the deploy decrypts it from a SOPS file.
        `external`: something outside Kix creates the Secret
        (`scope.mkSecretRef`, a `secret-ref` instance). `controller`: Kix
        creates the Secret empty and a controller fills it.
        `configuration`: a package renders software configuration into a
        Secret and classifies it so. The library does not verify the
        classification or that the package refuses credential keys, so
        listing this takes the package's word. A key the package marks
        plain (a username, a host) is accepted under every setting.
      '';
    };

    instances = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.attrsOf (
          lib.types.submodule {
            options = {
              package = lib.mkOption {
                type = lib.types.nullOr lib.types.raw;
                default = null;
                # `packages.stable.<name>` for an experimental package, and
                # the name of a removed package, are markers that carry the
                # error to show.
                apply =
                  package:
                  if package == null then
                    null
                  else if isMoved package || isRemoved package then
                    errors.fail package.error
                  else if builtins.isPath package then
                    errors.fail {
                      message = "An instance's `package` is set to the path ${toString package} without `import`.";
                      fix = "Write `package = import ${toString package};`.";
                    }
                  else
                    package;
                description = ''
                  The package function. types.raw avoids recursive merge
                  processing that would break lib.fix in package evaluation.
                  Omit `package` only when writing an `approve`-only block
                  for an instance that Kix adds automatically.
                  Two modules declaring the same (ns, instance) is caught
                  by the submodule merge at the instance level.
                '';
              };
              aliases = lib.mkOption {
                type = lib.types.nullOr (lib.types.listOf lib.types.str);
                default = null;
                description = ''
                  Extra dependency names that resolve to this instance, besides
                  its own name and the package's `meta.roles`. When `null` (the
                  default), Kix uses the package's `meta.defaultAliases`. Setting
                  a list replaces `meta.defaultAliases`, so `[ ]` clears them.

                  When a cluster runs multiple instances of the same service,
                  wire consumers explicitly with `deps.<argName> = ref.<ns>.<inst>`.
                '';
              };
              config = lib.mkOption {
                type = lib.types.deferredModule;
                default = { };
                description = ''
                  Instance configuration. Multiple modules can contribute
                  config to the same instance; they merge via deferredModule.
                  Use mkDefault/mkForce for priority control.
                '';
              };
              deps = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
                description = ''
                  Explicit DI overrides. Keys are package function arg names.
                  A value is `ref.<ns>.<inst>`, a list of such refs (the
                  package receives a list of instances), or any other value,
                  bound as it is. Collision = error (two modules setting same
                  dep for same instance must be resolved explicitly).
                '';
              };
              approve = lib.mkOption {
                type = lib.types.submodule { options = approveOptions false; };
                default = { };
                example = lib.literalExpression ''
                  { hostPath = [ "/var/log" ]; hostNetwork = true; }
                '';
                description = ''
                  Privileged settings (and `clusterAdmin` RBAC) approved for
                  this instance beyond `cluster.podSecurity`. Kix inspects each
                  rendered pod spec and RBAC manifest directly. Evaluation
                  fails if the instance uses a setting that
                  `cluster.podSecurity` blocks without a matching entry here,
                  or if an entry here is unused or already allowed by
                  `cluster.podSecurity` (such as `runAsRoot` when
                  `cluster.podSecurity` is `"baseline"`).
                '';
              };
              partsOverlays = lib.mkOption {
                # Use `raw` so the module system does not wrap overlay functions
                # and eagerly merge their return values while the `self` fixed
                # point is still being computed.
                type = lib.types.listOf lib.types.raw;
                default = [ ];
                description = ''
                  Parts overlay functions (scope: self: base: attrset).
                  Applied in order after package evaluation. Multiple modules
                  contribute overlays; they concatenate.
                '';
              };
              version = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
              };
              availability = lib.mkOption {
                type = lib.types.nullOr (lib.types.enum avail.levels);
                default = null;
                description = ''
                  Override cluster.availability.default for this instance. May
                  exceed the cluster default up to what the substrate allows.
                  "none" is the operator's escape hatch for a workload whose
                  replicas are not about availability.
                '';
              };
              replicasPerDomain = lib.mkOption {
                type = lib.types.attrsOf lib.types.raw;
                default = { };
                example = lib.literalExpression ''
                  { "Deployment/api" = { count = 3; reason = "Twelve replicas carry peak load across four nodes."; }; }
                '';
                description = ''
                  Maximum replicas per node (at availability `"node"`) or per
                  zone (at `"zone"`) for specific Deployments and StatefulSets
                  in this instance, keyed by `"<Kind>/<name>"`. Without an
                  entry, Kix allows at most 1 replica per node or zone.

                  Set each entry to `{ count; reason; }`, where `count` is an
                  integer of 2 or more and `reason` explains why multiple
                  replicas can share a node or zone. At `"node"`, Kix also sets
                  `maxUnavailable = count` on the workload's derived
                  `PodDisruptionBudget` so a node drain can evict all replicas
                  on one node. At `"zone"`, `count` applies per zone while each
                  node still holds at most 1 replica.
                  Overrides `replicasPerDomain` on the workload builder.
                  Ignored at `"none"` and `"pod"`.
                '';
              };
              surge = lib.mkOption {
                type = lib.types.attrsOf lib.types.raw;
                default = { };
                example = lib.literalExpression ''
                  { "Deployment/web" = { reason = "Each pod warms its cache before the old pod stops."; }; }
                '';
                description = ''
                  Allows specific Deployments in this instance, keyed by
                  `"Deployment/<name>"`, to start surge pods above
                  `spec.replicas` during a rollout at availability `"node"` or
                  `"zone"`.

                  Set each entry to `{ reason; }` explaining why new pods must
                  start before old pods stop. Without an entry, any Deployment
                  at `"node"` or `"zone"` whose `spec.strategy` allows
                  `maxSurge > 0` fails the build (`[K1335]`). Overrides `surge`
                  on the workload builder.
                '';
              };
              labelStyle = lib.mkOption {
                type = lib.types.enum [
                  "kix"
                  "helm"
                ];
                default = "kix";
                description = ''
                  Label convention for selectors and metadata.
                  "kix" uses app.kubernetes.io/* keys.
                  "helm" uses app/release keys for Helm compatibility.
                '';
              };
              selectorLabels = lib.mkOption {
                type = lib.types.nullOr (lib.types.attrsOf lib.types.str);
                default = null;
                description = ''
                  Override auto-generated selector labels. Use when the cluster has
                  immutable selectors (e.g. StatefulSet) that don't match the kix
                  or Helm naming convention.
                '';
              };
              selectors = lib.mkOption {
                type = lib.types.attrsOf (lib.types.attrsOf lib.types.str);
                default = { };
                example = lib.literalExpression ''
                  { "StatefulSet/web-db" = { app = "db"; release = "web"; }; }
                '';
                description = ''
                  Exact `spec.selector.matchLabels` for specific Deployments,
                  DaemonSets, and StatefulSets in this instance, keyed by
                  `"<Kind>/<name>"`. Use it to adopt an instance whose live
                  workloads each have a selector of their own. Kix adds the
                  labels to the workload's pod template, where they win over
                  the package's labels. Overrides `labelStyle` and
                  `selectorLabels` for the named workload.
                '';
              };
              extraDeps = lib.mkOption {
                type = lib.types.listOf lib.types.raw;
                default = [ ];
                description = ''
                  Additional dependencies for a kix.mkImport instance's
                  PackageInstance marker, for ordering that no value read
                  from another instance carries. Each entry is a resource or
                  `ref.<namespace>.<instance>`, which stands for that
                  instance's PackageInstance marker. Evaluation fails,
                  whether or not the instance is active, for any other
                  value, for a ref to the import itself, and for a non-empty
                  list on a managed instance. When the import is active, a
                  ref to an optional instance that is not active also fails;
                  a ref does not activate one.
                '';
              };
              optional = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Dormant instance: included in DI resolution but only deployed
                  if a non-optional instance transitively depends on it.
                  Lets cluster operators pre-configure instances with full control.
                '';
              };
            };
          }
        )
      );
      default = { };
    };

    availablePackages = lib.mkOption {
      type = lib.types.attrsOf lib.types.raw;
      default = { };
      description = ''
        Package registry for auto-instantiation. Accepts either raw package
        functions or attrsets { package, namespace?, aliases? }.
        When DI resolution fails for a required dep, the system checks this
        registry and auto-creates an instance with default config.
        Nice DX: availablePackages = packages;
        That puts the stable packages in the registry. Add an
        experimental package by name:
        availablePackages = packages // { inherit (packages.experimental) stackgres-operator; };

        A name that more than one entry answers (by entry name,
        meta.roles, meta.defaultAliases or the entry's aliases) is refused
        when something depends on it. Select one with an optional instance
        of that name, or remove the others from this registry.
      '';
    };

    autoNamespace = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Default namespace for auto-instantiated packages.
        null = co-locate with the requesting package's namespace.
        A string = place all auto-instances in this namespace.
        Per-package namespace overrides this.
      '';
    };

    namespaces = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            labels = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
            };
            annotations = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
            };
            resourceQuota = lib.mkOption {
              type = lib.types.nullOr lib.types.anything;
              default = null;
            };
            limitRange = lib.mkOption {
              type = lib.types.nullOr (lib.types.listOf lib.types.anything);
              default = null;
              example = [
                {
                  type = "Container";
                  default.cpu = "500m";
                  defaultRequest.cpu = "100m";
                }
              ];
              description = ''
                `spec.limits` entries for a `LimitRange` in this namespace.
                When set to a non-empty list, Kix creates
                `LimitRange/<namespace>-limits`. Any `type = "Container"`
                defaults satisfy unset container requests and limits during
                build-time `ResourceQuota` checks.
              '';
            };
            networkPolicies = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
            };
            podSecurity = lib.mkOption {
              type = lib.types.nullOr (
                lib.types.enum [
                  "privileged"
                  "baseline"
                  "restricted"
                ]
              );
              default = null;
              description = ''
                Pod Security Standards level enforced on this namespace
                (`pod-security.kubernetes.io/enforce`). When `null`, any
                namespace where Kix deploys packages uses the most permissive
                level required by its active instances' `approve` entries, or
                `cluster.podSecurity` if none require a wider level. Setting a
                level stricter than an active instance's approvals fails
                evaluation.
                kube-system, kube-public, kube-node-lease,
                `networkPolicy.platformNamespaces`, and namespaces where Kix
                deploys no package carry no label.
              '';
            };
          };
        }
      );
      default = { };
    };

    globalPartsOverlays = lib.mkOption {
      # `raw` for the reason given at `partsOverlays`.
      type = lib.types.listOf lib.types.raw;
      default = [ ];
      description = ''
        Parts overlay functions applied to ALL instances. Signature:
        scope → self → base → attrset. The overlay decides per-instance
        whether to act by inspecting base.
      '';
    };

    k8sVersion = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.addCheck lib.types.str versions.isVersion
        // {
          description = "Kubernetes version such as \"1.31\"";
        }
      );
      default = null;
      description = ''
        Target Kubernetes version (e.g. "1.31"). Used by package meta
        compatibility checks (meta.k8s.minVersion / maxVersion). A version
        less precise than a package's constraint is reported as a warning.
        Deploy, plan, and the operator stop when the cluster runs a different
        version, compared as precisely as written: "1.31" matches any 1.31.x.
        A value with a patch number, such as "1.31.4", stops the deploy after
        every patch upgrade, which managed clusters apply on their own.
      '';
    };

    cluster.provider = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Kubernetes distribution or provider (e.g. "k3s", "kind", "kubeadm",
        "eks", "talos"). The vendor field: carried for display/telemetry only.
        Nothing in the compiler may branch on it. Branch on cluster.roles,
        cluster.capabilities, or resolved role providers instead.
      '';
    };

    cluster.kubernetes.uid = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.addCheck lib.types.str (
          s: builtins.match "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" s != null
        )
        // {
          description = "lowercase UUID such as \"4d7b1c2e-9f3a-4b8e-a1c5-6d2e8f0a9b3c\"";
        }
      );
      default = null;
      description = ''
        The Kubernetes cluster this definition belongs to, named by the UID
        of its `kube-system` Namespace (`kubectl get namespace kube-system
        -o jsonpath='{.metadata.uid}'` or `kix status <cluster>`). That UID
        is set when the cluster is created and never changes. When set, the
        build carries it, and deploy, plan, rollback, hard gc, and the
        operator refuse to run the build against any other Kubernetes
        cluster. Once a bound build has deployed, that Kubernetes cluster
        also refuses builds that do not name it. Several Kix clusters on one
        Kubernetes cluster all set the same UID. null leaves the definition
        unbound.
      '';
    };

    cluster.recordNamespace = lib.mkOption {
      type = lib.types.str;
      default = "kube-system";
      description = ''
        The namespace that holds the PackageInstance record of each instance
        under a `_`-prefixed key, such as `instances._cluster`. Such an
        instance has no namespace of its own, and Kubernetes only stores a
        PackageInstance inside a namespace. Records of other instances stay
        in their own namespace. Kix does not create this namespace, so it
        must exist. Some managed services, such as GKE Autopilot, refuse
        writes to `kube-system`. Clusters there set another namespace that
        exists.
      '';
    };

    cluster.factBehavior = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = ''
        Per-kind override of the fact terminate/conduct table, keyed
        "group/Kind" (bare kinds collide across API groups). Normally the
        CRD-owning package declares behavior on the CRD itself (the
        `factBehavior` arg of `scope.mkCRD` / `scope.mkCRDRef`, delivered
        to every CR built via `scope.mkCR`); this option is the cluster
        operator's escape hatch: it wins over the CRD declaration and
        also covers builder-less CRs (helm-rendered, raw kind strings).
        Shape: `{ "stackgres.io/SGCluster" = { endpoint = "terminate" |
        "conduct"; podSelector = cr: { ... }; }; }`. "terminate" means the
        kind's controller dials the endpoints embedded in the resource, so
        netpol opens egress for the operand pods named by `podSelector`.
        "conduct" means the resource merely carries the values onward.
        Validated eagerly at cluster eval.
      '';
    };

    cluster.roles = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            binding = lib.mkOption {
              type = lib.types.nullOr (
                lib.types.enum [
                  "absent"
                  "shadowable"
                  "exclusive"
                ]
              );
              default = null;
              description = ''
                How the environment claims this role (linker semantics):
                - null: unknown; relying consumers warn.
                - "absent": role vacant; a managed instance fills it, a
                  consumer without one gets a link error.
                - "shadowable": environment provides a default (weak symbol,
                  usually paired with a platform import declaring the role);
                  a managed instance overrides cleanly.
                - "exclusive": environment owns the role (strong symbol);
                  a managed instance claiming it is an eval error pointing
                  at this axiom (e.g. kindnet on stock kind).
              '';
            };
            provider = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = ''
                Display name of the environment's implementation (e.g.
                "kindnet", "flannel"). Informational only; never branched on.
              '';
            };
          };
        }
      );
      default = { };
      description = ''
        Binding modes for environment-provided roles. Keys must be registry
        roles (kix/lib/eval/roles.nix). Managed packages never declare
        binding modes. A managed instance is strong by nature; modes exist
        only for the environment's claim on a role.
      '';
    };

    cluster.availability = {
      default = lib.mkOption {
        type = lib.types.enum avail.levels;
        description = ''
          The largest failure a workload must survive without downtime,
          cluster-wide: "none" (downtime on any failure or update is
          accepted), "pod" (a pod crash or rolling update), "node" (the loss
          of one node), "zone" (the loss of one zone). Derived from
          cluster.capabilities when unset: multiNode = false gives "none",
          two or more availabilityZones give "zone", otherwise "node".
          Packages map the level onto their replica counts and quorums; the
          compiler derives topology spread and a PodDisruptionBudget for
          every workload above one replica. A level the substrate cannot
          honour is an error. Per-instance override:
          instances.<ns>.<inst>.availability. The "Availability levels"
          page of the Kix docs explains the levels.
        '';
      };
      substrate = lib.mkOption {
        type = lib.types.enum avail.levels;
        readOnly = true;
        description = ''
          The largest level this cluster's capabilities can honour, and the
          default for cluster.availability.default.
        '';
      };
    };

    cluster.topology.zoneKey = lib.mkOption {
      type = lib.types.str;
      default = "topology.kubernetes.io/zone";
      description = ''
        The node label whose value names the availability zone. Cloud
        controllers set the well-known default; a cluster whose nodes are
        using custom labels (racks, hypervisor hosts, no cloud controller)
        names its own label here. A flavor may set it with mkDefault.
      '';
    };

    cluster.topology.hostKey = lib.mkOption {
      type = lib.types.str;
      default = "kubernetes.io/hostname";
      description = ''
        The node label whose value names the node. The kubelet sets the
        well-known default on every node, so this rarely changes.
      '';
    };

    cluster.topology.failureDomainKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = ''
        The topology keys a pod should be spread across on this cluster,
        outermost first. Computed from cluster.capabilities: zones declared
        and more than one gives [ zoneKey, hostKey ]; otherwise [ hostKey ];
        multiNode = false gives [ ]. Packages whose pods are rendered by an
        operator read this (clusterConfig.cluster.topology.failureDomainKeys)
        instead of naming a key.
      '';
    };

    cluster.capabilities = {

      multiNode = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Whether the cluster has multiple schedulable nodes. When false,
          pod anti-affinity and topology spread constraints are meaningless.
          null = unknown.
        '';
      };

      availabilityZones = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = "Known availability zones. null = unknown; [ ] = known single-zone.";
      };

      nodeAutoscaling = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Whether the cluster has built-in node autoscaling (cloud autoscaler,
          Karpenter, GKE Autopilot). When true, cluster.nodes is a snapshot
          and the actual node count may vary. null = unknown.
        '';
      };

      managedControlPlane = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Whether the control plane is managed by a provider (EKS, GKE, AKS).
          When true, kube-system components like CoreDNS/etcd are not user-managed,
          and deploying replacements will conflict. null = unknown.
        '';
      };

      podOwners = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Whether the cluster that runs the pods knows each pod's owner. In a
          virtual cluster it is false: the host cluster gets the pods
          without their Deployment or StatefulSet, and a PodDisruptionBudget
          with `maxUnavailable` then lets a drain evict nothing. When false,
          Kix writes `minAvailable` as a number. null = unknown, treated as
          true.
        '';
      };

      gpu = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Whether GPU scheduling (nvidia.com/gpu) is available. null = unknown.";
      };

      privilegedContainers = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Whether pods can run privileged, use hostNetwork, hostPID, etc.
          False on GKE Autopilot (GKE's admission webhook blocks privileged pods) and effectively
          false on OpenShift (SCC restricted by default). null = unknown:
          relying workloads warn instead of failing.
        '';
      };

      podSecurityEnforcement = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.enum [
            "privileged"
            "baseline"
            "restricted"
          ]
        );
        default = null;
        description = ''
          Pod Security Admission enforcement level, if any.
          null = no cluster-wide enforcement (individual namespaces may still set labels).
          "baseline" = GKE Autopilot default (enforced by GKE's admission webhook).
          "restricted" = OpenShift SCC default.
        '';
      };

      daemonSets = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Whether DaemonSets can be deployed. null = unknown.
        '';
      };

      criticalPriorityNamespaces = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = ''
          Namespaces where the cluster allows pods with either built-in
          PriorityClass, `system-node-critical` and `system-cluster-critical`.
          A namespace on the list must admit both classes.
          When set, any workload using either class outside these namespaces
          fails the build. The `gke` flavor sets this to `[ "kube-system" ]`
          because GKE admits each class only in a namespace with a
          ResourceQuota whose scope names that class. `null` means no known
          restriction.
        '';
      };

      fillsContainerRequests = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether the platform fills in missing container CPU and memory
          requests before Kubernetes checks `ResourceQuota`. When `true`,
          containers can omit CPU and memory requests even when a namespace
          quota caps `requests.cpu`, `requests.memory`, `cpu`, or `memory`.
          Limits are still required when a quota caps `limits.cpu` or
          `limits.memory`. The `gke-autopilot` flavor sets this to `true`.
        '';
      };
    };

    cluster.defaultLimits = {
      cpu = lib.mkOption {
        type = lib.types.enum defaultLimits.modes;
        default = defaultLimits.default.cpu;
        description = ''
          Whether packages apply their default CPU limits across the cluster.
          `"package"` keeps each package's default CPU limit. `"none"` drops
          default CPU limits declared with `kix.options.resources`, keeps all
          CPU requests and any `limits.cpu` set on an instance, and skips the
          `reliability.hasCpuLimit` scorecard rule. Many
          clusters set `"none"` because CPU limits throttle containers even
          when a node has idle CPU, while CPU requests still guarantee each
          container's share.
        '';
      };
      memory = lib.mkOption {
        type = lib.types.enum defaultLimits.modes;
        default = defaultLimits.default.memory;
        description = ''
          Whether packages apply their default memory limits across the
          cluster. `"package"` keeps each package's default memory limit.
          `"none"` drops default memory limits declared with
          `kix.options.resources`, keeps all memory requests and any
          `limits.memory` set on an instance, and skips the
          `reliability.hasMemoryLimit` scorecard rule. Keep
          this set to `"package"` unless you set `limits.memory` per
          instance or intend to run without memory limits.
          Kubernetes cannot throttle memory, so a container without a memory
          limit can exhaust a node's memory and cause the kernel to kill other
          pods on that node.
        '';
      };
    };

    # Node containerd paths and settings. Flavors set the defaults for their
    # node images, and host-level packages such as spegel read them.
    cluster.containerd = {
      socket = lib.mkOption {
        type = lib.types.strMatching "/.+";
        default = "/run/containerd/containerd.sock";
        description = "Path of containerd's gRPC socket on each node.";
      };
      registryConfigPath = lib.mkOption {
        type = lib.types.strMatching "/.+";
        default = "/etc/containerd/certs.d";
        description = "The CRI registry `config_path` on each node: the directory of per-registry `hosts.toml` files that containerd reads mirrors from.";
      };
      contentPath = lib.mkOption {
        type = lib.types.strMatching "/.+";
        default = "/var/lib/containerd/io.containerd.content.v1.content";
        description = "Path of containerd's content store on each node.";
      };
      discardUnpackedLayers = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          The CRI `discard_unpacked_layers` setting on each node. When true,
          containerd deletes an image's compressed layers once it has
          unpacked them, so a node cannot serve them to its peers. The
          kind, Talos, EKS, and GKE flavours set it to true, as their node
          images ship. null = unknown.
        '';
      };
    };

    cluster.maintenance = lib.mkOption {
      type = lib.types.submodule {
        options = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Whether the cluster is in a maintenance window. When true,
              tooling that consumes `cluster.out.maintenance` may suppress
              non-actionable pages or surface a banner.
            '';
          };
          reason = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Free-form human reason for the maintenance window.";
          };
          until = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              Optional ISO-8601 timestamp at which the maintenance window
              ends. Informational: kix does not auto-clear the flag.
            '';
          };
        };
      };
      default = { };
      description = ''
        Maintenance-mode marker. No-op at build time; consumers read the
        materialized form via `cluster.out.maintenance` (Alertmanager
        routing, operator UI, dashboards).
      '';
    };

    cluster.network = {
      podCidr = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Pod network CIDR (e.g. '10.244.0.0/16'). Read by the cilium
          package as its IPAM pool when it installs the chart with
          cluster-pool IPAM. The kind, k3s, and rke2 flavours set their
          defaults.
        '';
      };
      serviceCidr = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Service IP range in CIDR notation (for example, `"10.96.0.0/16"`). On
          EKS, standard `NetworkPolicy` generation excludes this range from
          outbound `world` rules, and uses its first IPv4 address for API server
          egress when `cluster.network.apiServer.cidrs` is empty.
        '';
      };
      nodeCidrs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "10.128.0.0/20" ];
        description = ''
          IP ranges of the cluster's nodes. Standard `NetworkPolicy` generation
          uses these ranges for rules targeting nodes (`host`, `remote-node`,
          `cluster`, and host-network scrape targets); if a policy targets nodes
          while this list is empty, the build fails. On GKE, Kix also excludes
          these ranges from outbound `world` rules. On EKS, nodes share VPC
          subnets with VPC endpoints, load balancers, and databases, so outbound
          `world` rules keep these ranges. Cilium ignores this option.
        '';
      };
      apiServer = {
        cidrs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "10.0.0.2/32" ];
          description = ''
            IP ranges that pods dial to reach the Kubernetes API server in
            standard `NetworkPolicy` egress rules. On GKE, set the control
            plane endpoint `/32` addresses (and update them if you rotate the
            control plane IP). On EKS, set `cluster.network.serviceCidr` so Kix
            derives the `kubernetes` Service `/32` address automatically, or set
            that `/32` address here. If a policy needs API server egress (such
            as for a workload bound to a `Role` or `ClusterRole`) and Kix has no
            API server address, the build fails. Kix does not check this address
            against the live cluster, so `kix plan` and `kix deploy` succeed
            even when it is wrong; existing connections stay open until pods
            restart, when they can no longer reach the API server. Cilium
            ignores this option.
          '';
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = 443;
          description = "TCP port of the Kubernetes API server for standard `NetworkPolicy` egress rules. Cilium ignores this option.";
        };
        sources = lib.mkOption {
          type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
          default = [ ];
          example = [ { cidr = "10.0.0.0/16"; } ];
          description = ''
            IP ranges or pods from which the Kubernetes API server calls
            admission webhooks and aggregated APIs in standard `NetworkPolicy`
            ingress rules. Each entry is `{ cidr = "..."; }` for an IP range or
            `{ namespace = "..."; podSelector = { ... }; }` for proxy pods.
            Defaults to the `konnectivity-agent` pods in `kube-system` on `gke`
            and `gke-autopilot`. On `eks`, set this to the control plane
            subnets. If a policy accepts ingress from `apiserver` while this
            list is empty, the build fails. Cilium ignores this option.
          '';
        };
      };
      dnsUpstream = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Upstream DNS resolvers. The coredns package's forward plugin reads them; empty means /etc/resolv.conf.";
      };
      loadBalancerForwardsFromPods = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether the cluster's load balancer forwards traffic from pods that
          rewrite packet destinations to a Service's cluster IP inside their
          own network namespace. k3s ServiceLB (klipper) works this way: a pod
          on each node accepts traffic on a host port and rewrites it to the
          cluster IP with iptables, bypassing `connect()` where a socket-level
          load balancer translates Service addresses.

          Defaults to `true` on `kix.flavors.k3s` while
          `cluster.roles.loadBalancer.binding` is `"exclusive"` (ServiceLB).
          When `true`, the `cilium` package sets
          `socketLB.hostNamespaceOnly = true` so Cilium translates Service IPs
          per packet for pod traffic.
        '';
      };
    };

    cluster.nodes = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            roles = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ "worker" ];
              description = "Node roles (e.g. 'control-plane', 'worker', 'storage', 'gpu').";
            };
            cpu = lib.mkOption {
              type = lib.types.nullOr lib.types.int;
              default = null;
              description = "vCPU count.";
            };
            memory = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Total memory, K8s quantity format (e.g. '16Gi').";
            };
            labels = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              description = "Node labels (topology, zone, etc).";
            };
            taints = lib.mkOption {
              type = lib.types.listOf lib.types.anything;
              default = [ ];
            };
          };
        }
      );
      default = { };
      description = ''
        Static node inventory. Packages can read this for topology-aware
        defaults (replica count, anti-affinity, storage pools).
        Leave empty for autoscaled or unknown-topology clusters.
      '';
    };

    scorecard = lib.mkOption {
      type = lib.types.submodule {
        options = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Evaluate the scorecard rules during the cluster build. On by
              default, with every built-in level capped at `maxDefaultLevel`
              (`warning`), so `kix check` reports findings without failing the
              build until you raise `maxDefaultLevel` or set a rule to `error`.
              When `false`, Kix does not run scorecard rules or write a
              scorecard report. Warning settings in `levels`, `exceptions`,
              `maxDefaultLevel`, and package `meta.warnings` still apply to
              library and package warnings.
            '';
          };
          rules = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = import ./rules { inherit lib; };
            defaultText = lib.literalExpression "kix.rules";
            description = ''
              Rule definitions. Nested attrset: { category.ruleName = rule; }.
              Each rule has: description, level, severity, check, and optional
              tags and appliesTo fields. Defaults to the full built-in set;
              setting this replaces it, so a cluster that wants the built-in
              set plus a change to one rule uses `levels` or `exceptions` instead.
            '';
          };
          maxDefaultLevel = lib.mkOption {
            type = lib.types.enum [
              "info"
              "warning"
              "error"
            ];
            default = "warning";
            description = ''
              Caps the level of every built-in scorecard rule, library
              warning, and package warning. Built-in `error` rules are lowered
              to the default cap (`warning`), so none of them fails the build
              unless you set `maxDefaultLevel = "error"` or set a rule to
              `error` in `levels` or `exceptions`. Rules that you define in
              `rules`, and levels set in `levels` or `exceptions`, are not
              capped. Setting `info` also lowers library warnings to `info`,
              hiding them from `kix build`, `kix plan`, `kix diff`, and
              `kix deploy` while keeping them in `kix check -v`.
            '';
          };
          ruleDefaults = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            description = ''
              Cluster-wide rule defaults. Currently supports:
              severity = "warning"|"error"|"info": default severity for rules
              that don't specify their own.
            '';
          };
          levels = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.either scorecardLevel (
                lib.types.submodule {
                  options = {
                    level = lib.mkOption {
                      type = lib.types.nullOr scorecardLevel;
                      default = null;
                      description = "Level for this rule across the cluster (`off`, `info`, `warning`, or `error`). Leave `null` to keep the built-in level.";
                    };
                    reason = lib.mkOption {
                      type = lib.types.nullOr lib.types.str;
                      default = null;
                      description = "Why this level is set. Required when `level` is `off` or lower than the rule's built-in level.";
                    };
                    honorPackageAcceptances = lib.mkOption {
                      type = lib.types.bool;
                      default = true;
                      description = ''
                        Whether to honor package `accept` entries for this
                        rule. Set to `false` to report findings even when a
                        package accepts them.
                      '';
                    };
                  };
                }
              )
            );
            default = { };
            example = lib.literalExpression ''
              {
                "reliability.hasLivenessProbe" = "error";
                "governance.hasOwner" = { level = "off"; reason = "One team runs this cluster."; };
              }
            '';
            description = ''
              Cluster-wide levels for scorecard rules and library warnings,
              keyed by exact name (no `*` wildcards). Each value is `off`,
              `info`, `warning`, `error`, or an attribute set with `level`,
              `reason`, and `honorPackageAcceptances`.
            '';
          };
          exceptions = lib.mkOption {
            type = lib.types.listOf (
              lib.types.submodule {
                options =
                  let
                    target =
                      description:
                      lib.mkOption {
                        type = lib.types.nullOr lib.types.str;
                        default = null;
                        inherit description;
                      };
                  in
                  {
                    rule = lib.mkOption {
                      type = lib.types.str;
                      description = "Rule or library warning name, `*`, or a prefix pattern such as `reliability.*` that matches at least one rule or warning.";
                    };
                    owner = target "Package `meta.owner` to match (exact name, `*`, or prefix pattern such as `platform-*`).";
                    namespace = target "Namespace to match (exact name, `*`, or prefix pattern such as `preview-*`).";
                    instance = target "Instance to match, as `<namespace>/<name>` (exact name only, no `*` wildcards).";
                    object = target "Kubernetes object to match, as `<Kind>/<name>` (exact name only, no `*` wildcards).";
                    container = target "Container name to match (exact name only, no `*` wildcards).";
                    level = lib.mkOption {
                      type = lib.types.nullOr scorecardLevel;
                      default = null;
                      description = "Level for matching findings (`info`, `warning`, or `error`). `off` is not allowed here; set `accept = true` to suppress matching findings instead.";
                    };
                    accept = lib.mkOption {
                      type = lib.types.bool;
                      default = false;
                      description = "Accept matching findings, like a package's `accept` entry. Set either `accept = true` or `level`.";
                    };
                    reason = lib.mkOption {
                      type = lib.types.nullOr lib.types.str;
                      default = null;
                      description = "Why this exception exists. Required when `accept = true` or when `level` is lower than a matched rule's built-in level.";
                    };
                  };
              }
            );
            default = [ ];
            example = lib.literalExpression ''
              [
                {
                  rule = "reliability.*";
                  namespace = "preview-*";
                  level = "info";
                  reason = "Preview environments live for a day.";
                }
              ]
            '';
            description = ''
              Scoped level overrides and acceptances. Each entry sets `rule`,
              at least one target (`owner`, `namespace`, `instance`, `object`,
              or `container`), and either `level` or `accept = true`. When
              multiple entries match a finding, the one with the most specific
              target wins (`container`, `object`, `instance`, `namespace`, then
              `owner`); ties go to an exact `rule` name over a `*` pattern. A
              matching exception overrides `levels` and package `accept`
              entries.
            '';
          };
          reportEveryUnusedAcceptance = lib.mkOption {
            type = lib.types.bool;
            default = false;
            internal = true;
            description = ''
              Report unused `accept` entries even for rules whose findings
              depend on cluster settings (`dependsOnClusterSettings = true`).
              Kix enables this when evaluating packages with default cluster
              settings.
            '';
          };
          knownAnnotationDomains = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "eks.amazonaws.com" ];
            description = ''
              Annotation domains handled outside Kix, such as cloud provider
              or organization annotations. The
              `architecture.annotationOwnerIsDependency` scorecard rule ignores
              these domains instead of requiring an in-cluster package that
              declares them in `meta.annotationDomains`.
            '';
          };
        };
      };
      default = { };
      description = "Build-time policy rules and severity settings for the cluster. The \"Scorecard and rules\" page of the Kix docs lists the rules.";
    };

    consumers = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            namespaces = lib.mkOption {
              type = lib.types.attrsOf (
                lib.types.submodule {
                  options = {
                    podSecurity = lib.mkOption {
                      type = lib.types.nullOr (
                        lib.types.enum [
                          "privileged"
                          "baseline"
                          "restricted"
                        ]
                      );
                      default = null;
                      description = ''
                        The Pod Security level of the namespaces this entry
                        grants. Kix refuses a consumer's build with a looser
                        level. With null here and on a pattern that matches
                        the name, the consumer chooses the level and may run
                        privileged pods, and Kix warns in this cluster's
                        build. If consumers share nodes, set both
                        a level and a `quota`.
                      '';
                    };
                    quota = lib.mkOption {
                      type = lib.types.attrsOf lib.types.str;
                      default = { };
                      example = {
                        pods = "4";
                        "requests.cpu" = "500m";
                      };
                      description = ''
                        The ResourceQuota `hard` limits of each namespace this
                        entry grants, with Kubernetes' key names. Each
                        namespace gets its own quota of these limits, so a
                        pattern allows this much for every namespace that
                        matches it. Kix refuses a consumer's build with a
                        higher limit or without one of them.

                        `limits.memory` and `limits.cpu` bound what the pods
                        may use, and `requests.*` what they reserve. A pod
                        can get round a quota on limits, with a limit of 0 or
                        with resources set on the pod and not on its
                        containers. To prevent that, set a small `min` and a
                        `default` for the same resource in `limitRange`.
                      '';
                    };
                    limitRange = lib.mkOption {
                      type = lib.types.listOf lib.types.anything;
                      default = [ ];
                      description = ''
                        `spec.limits` entries for a `LimitRange` in each
                        namespace this entry grants, such as default container
                        CPU and memory requests or limits. When non-empty, the
                        consumer cluster creates `LimitRange/<namespace>-limits`.
                        Kix refuses a consumer's build without the `min`,
                        `max`, and `maxLimitRequestRatio` set here, or without
                        a `default` or `max` for a resource that has a
                        `default` here. This list
                        replaces the consumer's own.
                        Any `type = "Container"` defaults satisfy unset
                        container requests and limits during build-time
                        `ResourceQuota` checks.
                      '';
                    };
                    max = lib.mkOption {
                      type = lib.types.nullOr lib.types.ints.positive;
                      default = null;
                      description = ''
                        The most namespaces matching this pattern the
                        consumer may create, exact names inside it included.
                        Only on a pattern. The consumer's build fails when it
                        renders more.
                      '';
                    };
                    secrets = lib.mkOption {
                      type = lib.types.listOf (
                        lib.types.submodule {
                          options = {
                            name = lib.mkOption { type = lib.types.str; };
                            keys = lib.mkOption {
                              type = lib.types.listOf lib.types.str;
                              default = [ ];
                            };
                            type = lib.mkOption {
                              type = lib.types.str;
                              default = "Opaque";
                            };
                          };
                        }
                      );
                      default = [ ];
                      description = ''
                        Secrets present in this namespace for the consumer to
                        use. Only on an exact name. The interface lists them
                        by name, keys, and type. Kix does not create them:
                        this cluster's own instances do, for example a
                        packages.secret instance in that namespace, or a
                        package that mints a credential per consumer.
                      '';
                    };
                  };
                }
              );
              example = lib.literalExpression ''
                {
                  "acme-*" = {
                    podSecurity = "restricted";
                    quota = { pods = "4"; "requests.memory" = "512Mi"; };
                    max = 3;
                  };
                  acme-db.quota."requests.memory" = "2Gi";
                  reports = { };
                }
              '';
              description = ''
                The namespaces the consumer may create and use, each key with
                the settings of the namespaces it grants. A key is an exact
                name, a prefix such as "acme-*", or "*" for every namespace
                that is not this cluster's. This cluster's namespaces are
                those its build renders into, and `reservedNamespaces`. One
                consumer may hold "*". A consumer's own patterns may not
                overlap, and no two consumers' keys may match the same
                namespace.

                A namespace takes the settings of the pattern that matches
                it, then those of its exact name on top: the exact name's
                `podSecurity` replaces the pattern's, and its `quota` keys
                replace the pattern's keys of the same name.
              '';
            };
            services = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              example = [ "data/postgres-shared" ];
              description = ''
                Instances of this cluster the consumer may use, as
                "namespace/instance". Each reaches the consumer as a
                `kix.mkImport` with the instance's `out` and roles.
              '';
            };
            clusterScoped = lib.mkOption {
              type = lib.types.listOf (
                lib.types.submodule {
                  options = {
                    kind = lib.mkOption { type = lib.types.str; };
                    name = lib.mkOption { type = lib.types.str; };
                  };
                }
              );
              default = [ ];
              description = "Cluster-scoped objects the consumer may render, by kind and name.";
            };
          };
        }
      );
      default = { };
      description = ''
        Other Kix clusters this cluster hosts on the same Kubernetes
        cluster, keyed by consumer name. A consumer names its own cluster
        and builds it from its own repository against the interface file
        this cluster writes for it (`kix-interface-acme.json`, loaded with
        `kix.interface`).
      '';
    };

    protectConsumerNamespaces = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Refuse changes to a consumer's Namespace, and to the ResourceQuotas
        and LimitRanges in it, from an account whose right to make them
        comes only from a RoleBinding in that namespace. Without this, a Role in the
        consumer's build can let its own pods loosen the Pod Security level
        or raise the quota. An account with a ClusterRoleBinding that allows
        these changes can still make them, and so can every pod that runs as
        such an account.

        Kix adds two ValidatingAdmissionPolicies to a cluster with
        `consumers`. They match only namespaces of its consumers.

        Set this to false if a consumer is deployed by an account that has
        these rights only through a RoleBinding. Then deploy this cluster with
        `kix deploy --prune`, which deletes the policies.
      '';
    };

    reservedNamespaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "kube-system" ];
      description = ''
        Namespaces this cluster claims without rendering into them, such as
        those the Kubernetes distribution creates. No consumer may use them.
      '';
    };

    secretsRecipient = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "age1...";
      description = ''
        The age public key that decrypts SOPS files where this cluster is
        deployed. Consumers find it in their interface and encrypt to it.
      '';
    };

    interfaces = lib.mkOption {
      type = lib.types.attrsOf lib.types.raw;
      default = { };
      description = ''
        Interface files this cluster is built against, keyed by the platform
        cluster's name. Set by `kix.interface`; cluster modules read the
        parsed file here, for example `config.interfaces.prod.secrets`.
      '';
    };

    # The netpol plugin sets these. Core evaluation reads the network policy
    # enforcer only through them, so it works without the plugin.
    networkPolicyEnforcer = {
      outFor = lib.mkOption {
        type = lib.types.raw;
        internal = true;
        default = _: _: null;
        description = ''
          Function `clusterCtx -> { namespaceName ? null; instanceName ? null; } -> out`
          that returns the `out` of the cluster's network policy enforcer
          (for example, Cilium) with `netpol` bound to the cluster's DNS peers.
          Returns `null` when network policy is disabled, when no instance
          provides the enforcer, or for the enforcer's own instance. Exposed to
          packages as `scope.networkPolicyEnforcer`.
        '';
      };
      policyKindsFor = lib.mkOption {
        type = lib.types.raw;
        internal = true;
        default = _: [ "NetworkPolicy" ];
        description = ''
          Function `clusterCtx -> [ kind ]` that returns the resource kinds
          accepted by `security.hasNetworkPolicy` as a namespace's network
          policy (`"NetworkPolicy"` plus the enforcer's `out.netpol.policyKinds`).
        '';
      };
    };

    # Each hook is a function `ctx -> result` or `{ priority ? 1000; fn; }`,
    # executed by ascending priority and then by name. Hook return values are
    # shape-checked and unknown keys fail at the call site.
    hooks = {
      workloadInterceptors = lib.mkOption {
        type = lib.types.attrsOf lib.types.raw;
        default = { };
        description = ''
          Hooks that run on each workload inside `scope.mkDeployment`,
          `mkStatefulSet`, `mkDaemonSet`, `mkJob`, `mkCronJob`, and
          `mkHelmWorkload` before Kix seals the workload manifest. Each entry
          is a function
          `ctx -> { requires ? [ ]; resources ? [ ]; warnings ? [ ]; podSpec ? { }; spec ? { }; marks ? { }; }`
          (or `{ priority ? 1000; fn; }`).

          `requires` entries are added to the workload's `requires` before
          sealing, so they deploy before the workload. `podSpec` fields are
          merged into the pod spec (`spec.template.spec`, or
          `spec.jobTemplate.spec.template.spec` on a CronJob), and `spec`
          fields are merged into the workload's `spec` (for example, `strategy`
          on a Deployment). `spec` cannot set `selector`, `template`, or
          `jobTemplate`. In both `podSpec` and `spec`, fields already set on
          the workload take precedence, and earlier interceptors override later
          ones.
          `resources` are attached via `_build.injectedResources` and added to the
          instance's resources without making the workload depend on them.
          `warnings` are reported on the instance as `library.hookWarning`.
          `marks` is stored on the sealed workload under the hook's name so
          the matching `instanceProcessors.<name>` hook can read it via
          `ctx.marksOf workload`. Other hooks cannot read another hook's
          marks.

          An interceptor receives only `ctx` (the unsealed workload input,
          cluster metadata, and instance metadata) and must not evaluate the
          workload under construction, which would cause infinite recursion.
          `ctx.availability` holds the workload's resolved availability record,
          `ctx.replicasPerDomain` holds `{ count; reason; }` or `null`, and
          `ctx.surge` holds `{ reason; }` or `null`.
          Build companion resources with `ctx.emit` (`mkResource`,
          `mkClusterResource`, and `inNamespace`), which sets the derived-by
          annotation (`kixKeys.derivedBy`) to the hook's name.
        '';
      };
      instanceProcessors = lib.mkOption {
        type = lib.types.attrsOf lib.types.raw;
        default = { };
        description = ''
          Named per-instance processors, run after the instance's parts
          fixpoint settles.
          fn :: ctx -> { resources ? [ ]; warnings ? [ ]; }
          `ctx.marksOf resource` returns the `marks` attribute set recorded
          by `workloadInterceptors.<name>` on `resource` (or `{ }` if none).
          Returned resources join the instance's owned resource set and its
          PackageInstance inverse deps. Resource emission goes through
          `ctx.emit`, which sets the derived-by annotation (`kixKeys.derivedBy`) to the
          hook's name.
        '';
      };
      clusterProcessors = lib.mkOption {
        type = lib.types.attrsOf lib.types.raw;
        default = { };
        description = ''
          Named cluster-level processors, run during cluster aggregation.
          fn :: ctx -> { resources ? [ ]; checks ? [ ]; warnings ? [ ]; }
          Returned resources join the cluster resource set and become the
          Activation CR's extraDeps in hook execution order. That order is
          content-addressed into the manifest set, so priorities are part
          of the output contract. `ctx.emit.mkResource` sets the
          derived-by annotation (`kixKeys.derivedBy`) on each resource it builds to the
          hook's name. A check is any lazy value that throws its
          own error message on failure; all checks are forced before the
          cluster result is returned.
        '';
      };
    };
  };

  config = {
    cluster.availability.default = lib.mkDefault config.cluster.availability.substrate;
    cluster.availability.substrate = (avail.substrate config.cluster.capabilities).level;
    cluster.topology.failureDomainKeys = avail.failureDomainKeys {
      inherit (config.cluster) capabilities;
      inherit (config.cluster.topology) zoneKey hostKey;
    };
  };
}
