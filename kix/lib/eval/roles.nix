# Define the fixed set of cluster infrastructure roles that packages can claim
# via `meta.roles`, and index the roles and annotation domains the instances
# claim. Each role name also serves as a dependency alias, populates the
# provider index, and is checked against environment role bindings
# (`cluster.roles.<name>.binding`) at evaluation time.
#
# Out-contracts check only top-level attribute presence on the provider's `out`
# and run lazily through `findRoleProvider` so provider instances are not
# forced out of fixpoint order. Consumers validate deeper interface shapes
# (such as `plugins/netpol/interface.nix`). `findRoleProvider` returns the one
# provider of a role, and a managed instance takes precedence over an import,
# for roles and for annotation domains alike.

{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  inherit (import ../core/util.nix { inherit lib; }) instanceLabel;
  inherit (import ./helpers.nix { inherit lib; }) instKey;
  packageLib = import ../core/package.nix { inherit lib; };
in
rec {
  registry = {
    "network-policy-enforcer" = {
      description = "NetworkPolicy enforcement engine (CNP-capable CNI). Consumed by the netpol plugin and the scope.networkPolicyEnforcer handle.";
      outContract = [ "netpol" ];
    };

    dns = {
      description = "Cluster DNS provider. Workloads depend on its root resource for deploy ordering, and consumers read `out.fqdn`. A `dns` package may set `meta.dnsPeers`, and a `dns` import may pass `dnsPeers` to `kix.mkImport`, to list the endpoints that generated network policies allow on UDP and TCP port 53. When unset, policies allow pods labeled `k8s-app: kube-dns` in `kube-system`.";
      outContract = [ "fqdn" ];
    };

    storageClasses = {
      description = "StorageClass provider. Consumers (persistent-volume-claim, stackgres-cluster, ...) read out.storageClassName, the class a claim uses when it names none.";
      outContract = [ "storageClassName" ];
    };

    cni = {
      description = "Pod network owner. No out contract yet. The role exists for binding-mode conflicts: an exclusive environment CNI (kindnet on stock kind) refuses a managed one at eval instead of breaking the cluster at deploy. Under shadowable the environment installed the CNI, usually declared as a platform import claiming this role (rke2: platform-cilium), and a claimant such as the cilium package configures or uses it.";
      outContract = [ ];
    };

    loadBalancer = {
      description = "Service type=LoadBalancer implementation. Presence (managed provider or environment binding) gates LoadBalancer Services. A provider that serves only one spec.loadBalancerClass publishes it as out.loadBalancerClass. A Service of that class then depends on the provider, and a Service without a class gets a warning.";
      outContract = [ ];
    };

    metricsApi = {
      description = "The resource metrics API (metrics.k8s.io), one per cluster. Presence (managed provider or environment binding) gates HorizontalPodAutoscalers on resource metrics and the descheduler's KubernetesMetrics source. An environment that runs its own metrics-server binds the role exclusive, so a second APIService for metrics.k8s.io is refused at eval.";
      outContract = [ ];
    };

    registryMirror = {
      description = "Node-local OCI registry mirror that containerd on every node tries before the upstream registry (Spegel), one per cluster. No out contract: the role exists for binding-mode conflicts. k3s and RKE2 embed Spegel behind `embedded-registry: true`; a cluster that turns it on binds the role exclusive, so a spegel instance is refused at eval.";
      outContract = [ ];
    };

    gatewayApi = {
      description = "Kubernetes Gateway API CRDs (gateway.networking.k8s.io), one set per cluster. Gateway API controllers read CRD handles from out.crds. Environments that pre-install these CRDs set cluster.roles.gatewayApi.binding = \"exclusive\" so Kix rejects a duplicate managed set during evaluation.";
      outContract = [ "crds" ];
    };

    cloudIdentity = {
      description = "Configures pod cloud identities on AWS, Google Cloud, or Azure (EKS IRSA or Pod Identity, Workload Identity Federation for GKE, Microsoft Entra Workload ID on AKS, or a self-hosted webhook). The provider exposes a cloud identity mechanism at out.cloudIdentity, which renders kix.cloudIdentity.aws, kix.cloudIdentity.gcp, and kix.cloudIdentity.azure dependencies into ServiceAccount annotations and pod labels. The eks, gke, gke-autopilot, and aks flavors provide this role as an import; a managed package claiming the role overrides the import.";
      outContract = [ "cloudIdentity" ];
    };

    snapshotController = {
      description = "CSI snapshot controller and the snapshot.storage.k8s.io API, one per cluster. Consumers build VolumeSnapshotClass and VolumeSnapshot through out.crds. An environment that runs its own controller binds the role exclusive, so a second, managed controller is refused at eval.";
      outContract = [ "crds" ];
    };
  };

  roleNames = builtins.attrNames registry;

  knownRolesHint = "Known roles: ${builtins.concatStringsSep ", " roleNames}";

  # Validate that `role` is a registered role name.
  assertKnownRole =
    context: role:
    if registry ? ${role} then
      role
    else
      fail {
        message = "unknown role '${role}' (${context}). ${knownRolesHint}.";
        fix = "Choose a supported role from this list. For dependency aliases, use meta.defaultAliases.";
      };

  # Verify that `out` contains all attributes required by `role` and return `out`.
  checkOutContract =
    {
      role,
      providerLabel,
      out,
    }:
    let
      required = registry.${role}.outContract;
      missing = if out == null then required else builtins.filter (attr: !(out ? ${attr})) required;
    in
    if required != [ ] && missing != [ ] then
      fail {
        message = "'${providerLabel}' declares role '${role}' but its out is missing required fields.";
        fix = "Add these fields to the provider package: ${builtins.concatStringsSep ", " missing}.";
      }
    else
      out;

  # Map each namespace and instance to its roles and import state from peeked
  # metadata without forcing the instance fixpoint. Validate role names against
  # the registry here so an unknown `meta.roles` entry fails immediately with
  # the declaring instance named.
  #
  # A role has one provider for the whole cluster, and every namespace orders
  # after it or reads it. So a claimant with `meta.scope = "namespace"`, which
  # no other namespace may use, is refused.
  buildRolesIndex =
    { instances, peekedMetas }:
    lib.mapAttrs (
      nsName: nsInsts:
      lib.mapAttrs (
        instName: instCfg:
        let
          peeked = peekedMetas.${nsName}.${instName};
          claimed = map (assertKnownRole "meta.roles of instance ${nsName}/${instName}") (
            peeked.roles or [ ]
          );
          isImport = packageLib.isImport instCfg.package;
          names = builtins.concatStringsSep ", " (map (r: "'${r}'") claimed);
          roleNoun = if builtins.length claimed == 1 then "role" else "roles";
          who = if isImport then "This `kix.mkImport`" else "This package";
          scopeField = if isImport then "scope" else "meta.scope";
        in
        {
          roles =
            if claimed != [ ] && (peeked.scope or null) == "namespace" then
              fail {
                id = "K1515";
                instance = instKey nsName instName;
                message = "${who} claims ${roleNoun} ${names} and sets `${scopeField} = \"namespace\"`. A cluster role serves every namespace, so its provider cannot be limited to one namespace.";
                fix =
                  if isImport then
                    "Remove `scope = \"namespace\"` from the `kix.mkImport` call, or remove ${names} from `roles`."
                  else
                    "Remove `meta.scope = \"namespace\"` from the package, or remove ${names} from `meta.roles`.";
              }
            else
              claimed;
          inherit isImport;
          autoInstantiatedFor = instCfg._autoInstantiatedFor or null;
        }
      ) nsInsts
    ) instances;

  # Map each annotation domain in `meta.annotationDomains` to its declaring
  # namespace and instance, and whether that instance is an import. Operator
  # packages declare the annotation domains they manage (for example,
  # `reflector.v1.k8s.emberstack.com`), and an import declares the domains
  # something in the environment reads (a flavour's `eks.amazonaws.com`).
  # The scorecard's `architecture.annotationOwnerIsDependency` rule checks
  # consumers against this index. Because annotation domains are upstream
  # operator identifiers, the declarations themselves form the registry. A
  # managed instance takes precedence over an import, as it does for a role,
  # and two declarers of the same kind fail immediately.
  buildAnnotationDomainIndex =
    { instances, peekedMetas }:
    builtins.foldl'
      (
        acc: entry:
        builtins.foldl' (
          acc': domain:
          let
            _shape =
              if !(lib.hasInfix "." domain) || lib.hasInfix "/" domain then
                fail {
                  instance = instKey entry.ns entry.inst;
                  message = "meta.annotationDomains contains '${domain}', which is not a valid annotation domain.";
                  fix = "Use a domain such as \"reflector.v1.k8s.emberstack.com\".";
                }
              else
                null;
            existing = acc'.${domain} or null;
            declarer = {
              inherit (entry) ns inst isImport;
            };
          in
          builtins.seq _shape (
            if existing == null then
              acc' // { ${domain} = declarer; }
            else if existing.isImport != entry.isImport then
              acc' // { ${domain} = if entry.isImport then existing else declarer; }
            else
              fail {
                message = "annotation domain '${domain}' is declared by two instances: ${existing.ns}/${existing.inst} and ${entry.ns}/${entry.inst}.";
                fix = "Exactly one package may own an annotation domain.";
              }
          )
        ) acc entry.domains
      )
      { }
      (annotationDomainDeclarers {
        inherit instances peekedMetas;
      });

  annotationDomainDeclarers =
    { instances, peekedMetas }:
    builtins.concatMap (
      nsName:
      builtins.concatMap (
        instName:
        let
          domains = (peekedMetas.${nsName}.${instName}).annotationDomains or [ ];
        in
        if domains == [ ] then
          [ ]
        else
          [
            {
              ns = nsName;
              inst = instName;
              isImport = packageLib.isImport instances.${nsName}.${instName}.package;
              inherit domains;
            }
          ]
      ) (builtins.attrNames instances.${nsName})
    ) (builtins.attrNames instances);

  roleCandidates =
    {
      role,
      rolesIndex,
    }:
    builtins.concatMap (
      nsName:
      builtins.concatMap (
        instName:
        let
          entry = rolesIndex.${nsName}.${instName};
        in
        if builtins.elem role entry.roles then
          [
            {
              ns = nsName;
              inst = instName;
              inherit (entry) isImport;
              autoInstantiatedFor = entry.autoInstantiatedFor or null;
            }
          ]
        else
          [ ]
      ) (builtins.attrNames rolesIndex.${nsName})
    ) (builtins.attrNames rolesIndex);

  # Resolve a role to its provider `{ ns, inst, isImport }`, or null when none
  # is declared. Managed instances take precedence over imports. Reject
  # multiple managed providers, multiple import providers when no managed
  # provider exists, or any managed provider when the environment binding is
  # `"exclusive"`.
  findRoleProvider =
    {
      role,
      rolesIndex,
      clusterRoles ? { },
    }:
    let
      _known = assertKnownRole "findRoleProvider" role;
      candidates = roleCandidates { inherit role rolesIndex; };
      managed = builtins.filter (c: !c.isImport) candidates;
      imports = builtins.filter (c: c.isImport) candidates;
      binding = clusterRoles.${role}.binding or null;
      envProvider = clusterRoles.${role}.provider or null;
      fmt =
        cs:
        builtins.concatStringsSep ", " (
          map (c: instanceLabel (instKey c.ns c.inst) c.autoInstantiatedFor) cs
        );
    in
    builtins.seq _known (
      if managed != [ ] && binding == "exclusive" then
        fail {
          message =
            "role '${role}' is already provided by the cluster environment"
            + lib.optionalString (envProvider != null) " (${envProvider})"
            + " (cluster.roles.${role}.binding = \"exclusive\"), so Kix cannot also deploy ${fmt managed}.";
          fix =
            "Remove ${fmt managed} from your cluster definition."
            + "\nIf you disabled ${
              if envProvider != null then envProvider else "the environment's '${role}' provider"
            } on this cluster and want ${fmt managed} to replace it, set `cluster.roles.${role}.binding = \"absent\";` in your cluster definition.";
        }
      else if builtins.length managed > 1 then
        fail {
          message = "role '${role}' is claimed by multiple instances (via meta.roles = [ \"${role}\" ]): ${fmt managed}. A cluster can have only one active provider per role.";
          fix = "Keep one of these instances in your cluster definition and remove the others.";
        }
      else if managed != [ ] then
        builtins.head managed
      else if builtins.length imports > 1 then
        fail {
          message = "role '${role}' is claimed by multiple kix.mkImport instances: ${fmt imports}. A cluster can have only one environment import per role.";
          fix = "Keep one import for role '${role}' and remove the others.";
        }
      else if imports != [ ] then
        builtins.head imports
      else
        null
    );

  # Validate all `cluster.roles` keys and force provider resolution for every
  # known role so exclusive-binding conflicts and duplicate providers fail even
  # when no consumer requests the role.
  checkRoleBindings =
    {
      clusterRoles,
      rolesIndex,
    }:
    let
      _keys = map (assertKnownRole "cluster.roles") (builtins.attrNames clusterRoles);
      lookups = map (
        role:
        findRoleProvider {
          inherit role rolesIndex clusterRoles;
        }
      ) roleNames;
    in
    builtins.seq (builtins.deepSeq _keys null) (
      builtins.foldl' (acc: l: builtins.seq l acc) null lookups
    );
}
