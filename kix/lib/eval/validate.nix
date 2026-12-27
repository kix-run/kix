# Validate cross-resource references and selectors across a cluster's rendered
# manifests.
#
# `crossResourceFailures { manifests, identityHashes, owners, externalNames, createdPods }`
# returns a list of failures. A failure is `{ rule; message; fix ? ; id ? ; }`.
# `rule` is the check's name in the registry of findings
# (`rules/registry.nix`), and `fix` is set when the check knows what to change. `identityHashes` and `owners` align with
# `manifests` and record the store hash used in `kix.run/depends-on` and the
# `<namespace>/<instance>` owner of each resource. `externalNames` contains
# `<namespace>/<name>` entries marked with `kix.untrackedRef` before string
# context is stripped. `createdPods` lists `{ ns; labels; }` for pods that
# packages declare with `scope.createdPods`, which Kix does not render;
# selectors may match them. Import markers (`PackageInstance` resources with
# `kix.run/import-kind` and `kix.run/import-name`) satisfy reference and
# selector lookups for the external resources they represent.
#
# These checks verify that referenced resources and pod labels exist in the
# rendered manifest set after string context is stripped. Provenance checks
# that inspect string context live in `kix/lib/rules/`.

{ lib }:

let
  kixAnnotations = import ../core/annotations.nix;
  helpers = import ./helpers.nix { inherit lib; };
  normalize = import ../core/normalize.nix { inherit lib; };
  validateCrds = import ./validate-crds.nix { inherit lib; };
  validateKeys = import ./validate-keys.nix { inherit lib; };
  validateRbac = import ./validate-rbac.nix { inherit lib; };
  inherit (import ./validate-schema.nix { inherit lib; }) schemaFailures;
  kixKeys = kixAnnotations.keys;
  labelSelector = import ../core/label-selector.nix { inherit lib; };
  inherit (import ../core/util.nix { inherit lib; })
    listOr
    groupOf
    namespaceOf
    splitList
    ;
  workloadKinds = import ../core/workload-kinds.nix { inherit lib; };
  podSpecReader = import ../core/pod-spec.nix { inherit lib; };

  # The policy kinds check 12 reads, each with its API group.
  checkedPolicyGroups = {
    NetworkPolicy = "networking.k8s.io";
    CiliumNetworkPolicy = "cilium.io";
  };

  # The network policy kinds `kix.run/operand-of` may not name, as
  # "<group>/<Kind>". A policy does not create pods.
  policyKindIds = (import ../core/resource.nix { inherit lib; }).networkPolicyKindIds;
in
rec {
  # Return what `crossResourceFailures` takes as `rbacSources` for one
  # resource's manifest, read before its string context is stripped.
  rbacSourcesOf = validateRbac.sourcesOf;

  # Return the warnings about unknown resource names in roles that come
  # from upstream (`eval/validate-rbac.nix`), for the arguments
  # `crossResourceFailures` takes.
  rbacWarnings =
    {
      manifests,
      owners,
      rbacSources,
      ...
    }:
    (validateRbac.findings {
      inherit manifests owners;
      sources = rbacSources;
    }).warnings;

  # Return a failure of `crossResourceFailures` as one text, for tests.
  failureText =
    f:
    if builtins.isString f then
      f
    else
      lib.optionalString (f ? id) "[${f.id}] "
      + f.message
      + lib.optionalString (f ? fix) "\nFix: ${f.fix}";

  crossResourceFailures =
    {
      manifests,
      # Lists aligned with `manifests`. A null entry leaves that resource out
      # of dependency walks (check 21 then finds no declaration it depends
      # on) and unnamed in messages.
      identityHashes,
      owners,
      externalNames ? { },
      createdPods ? [ ],
      # What `rbacSourcesOf` returns for each manifest, aligned with
      # `manifests`. Null treats every role's rules as written in the
      # build.
      rbacSources ? null,
      # The CRDs that references give as `definition`, as manifests.
      crdDefinitions ? [ ],
    }:
    let
      resources = manifests;

      # --- Helpers ---

      entries = lib.imap0 (i: r: {
        inherit r;
        hash = builtins.elemAt identityHashes i;
        owner = builtins.elemAt owners i;
        # A hook built it, and its manifest says so. Only a hook's emitter
        # writes the annotation, because the package builders refuse it.
        hookBuilt = (r.metadata.annotations or { }) ? ${kixKeys.derivedBy};
      }) resources;

      byHash = builtins.listToAttrs (
        map (e: {
          name = e.hash;
          value = e;
        }) (builtins.filter (e: e.hash != null) entries)
      );

      describe =
        r:
        let
          ns = r.metadata.namespace or null;
          name = r.metadata.name or "unnamed";
        in
        if ns == null then "${r.kind} ${name}" else "${r.kind} ${ns}/${name}";

      instanceClause = owner: if owner == null then "" else " (instance ${owner})";

      # Map each resource hash to the dependency hashes in `kix.run/depends-on`,
      # stripping the relation before the hash (`requires:`, `controller:`,
      # `extra:`).
      depHashesByHash = lib.mapAttrs (
        _: e:
        map (d: lib.last (lib.splitString ":" d)) (
          splitList (e.r.metadata.annotations.${kixKeys.dependsOn} or "")
        )
      ) byHash;

      # Return the set of resource hashes transitively reachable through
      # `kix.run/depends-on`.
      dependencyClosure =
        e:
        if e.hash == null then
          { }
        else
          lib.genAttrs (helpers.closure {
            key = h: h;
            next = h: depHashesByHash.${h} or [ ];
          } depHashesByHash.${e.hash}) (_: true);

      resourceId =
        r:
        let
          ns = r.metadata.namespace or "cluster-scoped";
          name = r.metadata.name or "unnamed";
        in
        "${r.kind}/${ns}/${name}";

      # The last of several resources with one id wins, as the duplicate
      # check reports them separately.
      byId = builtins.listToAttrs (
        map (r: lib.nameValuePair (resourceId r) r) (lib.reverseList resources)
      );

      # Collect import markers (`PackageInstance` resources with
      # `kix.run/import-kind` and `kix.run/import-name`) that represent
      # external resources.
      importMarkers = builtins.concatMap (
        r:
        let
          anns = r.metadata.annotations or { };
          kind = anns.${kixKeys.importKind} or null;
          iname = anns.${kixKeys.importName} or null;
        in
        if r.kind == "PackageInstance" && kind != null && iname != null then
          [
            {
              inherit kind iname anns;
              ns = anns.${kixKeys.importNamespace} or r.metadata.namespace or "cluster-scoped";
            }
          ]
        else
          [ ]
      ) resources;

      importIds = builtins.listToAttrs (
        map (m: {
          name = "${m.kind}/${m.ns}/${m.iname}";
          value = m.anns;
        }) importMarkers
      );

      # Index cluster-scoped import markers by `<kind>/<name>` so they resolve
      # from any namespace.
      clusterImportIds = builtins.listToAttrs (
        map (m: {
          name = "${m.kind}/${m.iname}";
          value = true;
        }) (builtins.filter (m: isClusterScopedKind m.kind) importMarkers)
      );

      # Report whether `kind` is a built-in cluster-scoped kind that can
      # resolve across namespaces.
      isClusterScopedKind = kind: builtins.elem kind helpers.builtInClusterScopedKinds;

      # Check whether `kind` `name` resolves in namespace `ns`, as a
      # cluster-scoped resource, through an import marker, or via
      # `kix.untrackedRef`.
      hasResource =
        kind: ns: name:
        byId ? "${kind}/${ns}/${name}"
        || (isClusterScopedKind kind && byId ? "${kind}/cluster-scoped/${name}")
        || importIds ? "${kind}/${ns}/${name}"
        || (isClusterScopedKind kind && clusterImportIds ? "${kind}/${name}")
        || externalNames ? "${ns}/${name}"
        || externalNames ? "cluster-scoped/${name}";

      # Collect pod labels that stand for pods Kix does not render, so
      # Services, NetworkPolicies, and PDBs can select them: the selectors on
      # ServiceRef import markers (`kix.run/service-selector`), and the labels
      # packages declare with `scope.createdPods`.
      refPodSelectors =
        builtins.concatMap (
          r:
          let
            anns = r.metadata.annotations or { };
          in
          if r.kind == "PackageInstance" && anns ? ${kixKeys.serviceSelector} then
            [
              {
                ns = r.metadata.namespace or "cluster-scoped";
                labels = builtins.fromJSON anns.${kixKeys.serviceSelector};
              }
            ]
          else
            [ ]
        ) resources
        # Pods declared with `scope.createdPods`, which operators or people
        # create at runtime, match a selector the same way.
        ++ createdPods;
      selectsRefPods =
        ns: selector: builtins.any (w: w.ns == ns && selectorMatches selector w.labels) refPodSelectors;

      workloads = builtins.filter (r: builtins.elem r.kind workloadKinds.builtKinds) resources;
      nsOf = namespaceOf;

      # Check whether `selector` matches any workload pod template in namespace `ns`.
      selectsPodsIn =
        ns: selector: builtins.any (w: nsOf w == ns && selectorMatches selector (getPodLabels w)) workloads;

      getPodSpec = podSpecReader.podSpecOf;
      # Return the objects of `kind` that workload `w`'s pod spec names and
      # `keep` accepts, one per name and source.
      referencesOf =
        kind: keep: w:
        lib.unique (
          map (ref: { inherit (ref) name source; }) (
            builtins.filter (ref: ref.kind == kind && ref.subPath == null && keep ref) (
              podSpecReader.references (getPodSpec w)
            )
          )
        );
      getPodLabels = r: (podSpecReader.podTemplateOf r).metadata.labels or { };

      selectorMatches = labelSelector.matches;
      # Return true when the label map `selector`, such as a Service's
      # `spec.selector`, matches `labels`.
      mapMatches = selector: selectorMatches { matchLabels = selector; };

      # --- Allowlists for external references ---

      # Report whether `name` is a built-in cluster role provided by Kubernetes.
      externalRoleRef =
        name:
        lib.hasPrefix "system:" name
        || lib.hasSuffix "-psp" name
        || builtins.elem name [
          "admin"
          "cluster-admin"
          "edit"
          "view"
          # The kube-system Role that reads the extension-apiserver-authentication
          # ConfigMap, which an aggregated API server needs.
          "extension-apiserver-authentication-reader"
        ];

      # A Service, network policy, or PodDisruptionBudget can select pods
      # that a controller creates at runtime, so no pod template in the build
      # matches it. It sets `kix.run/operand-of` to name the resource whose
      # controller creates those pods: "<group>/<Kind>/<name>" for a resource
      # in its own namespace, or "<group>/<Kind>/<namespace>/<name>" for one
      # in another namespace. The target must be a kind that can stand for
      # those pods: a built-in workload kind, a custom resource, which is any
      # kind outside the built-in API groups, or an Ingress, whose controller
      # may run pods for it (cert-manager's HTTP-01 solvers, a proxy for each
      # Ingress). A network policy kind never stands for pods, although
      # Cilium's are custom resources. Restricting the kind stops the
      # annotation from naming a ConfigMap, the policy itself, or another
      # policy, any of which would let a selector with a typo pass.
      operandOfAnnotation = kixKeys.operandOf;
      resourceIds = builtins.listToAttrs (
        map (r: {
          name = "${groupOf (r.apiVersion or "")}/${r.kind}/${
            r.metadata.namespace or "cluster-scoped"
          }/${r.metadata.name or "unnamed"}";
          value = true;
        }) resources
      );
      operandOf = obj: obj.metadata.annotations.${operandOfAnnotation} or null;
      isPolicyKind = group: kind: builtins.elem "${group}/${kind}" policyKindIds;
      isOperandKind =
        group: kind:
        (workloadKinds.kinds ? ${kind} && workloadKinds.kinds.${kind}.group == group)
        || (group == "networking.k8s.io" && kind == "Ingress")
        || !(validateCrds.isBuiltInGroup group);

      # Parse the operand-of annotation on `obj` into
      # `{ decl; group; kind; namespace; name; }`, with `namespace` defaulting
      # to the namespace of `obj`. Return null when it is absent, and
      # `{ decl; malformed = true; }` when it has neither three nor four parts,
      # or when the four-part namespace is empty or "cluster-scoped".
      # `resourceIds` files cluster-scoped resources under that word, which
      # would make any cluster-scoped resource a target.
      operandTarget =
        obj:
        let
          decl = operandOf obj;
          parts = lib.splitString "/" decl;
          at = builtins.elemAt parts;
          count = builtins.length parts;
        in
        if decl == null then
          null
        else if count == 3 then
          {
            inherit decl;
            group = at 0;
            kind = at 1;
            namespace = obj.metadata.namespace or "cluster-scoped";
            name = at 2;
          }
        else if
          count == 4
          && !(builtins.elem (at 2) [
            ""
            "cluster-scoped"
          ])
        then
          {
            inherit decl;
            group = at 0;
            kind = at 1;
            namespace = at 2;
            name = at 3;
          }
        else
          {
            inherit decl;
            malformed = true;
          };

      # Return "absent", "malformed", "wrong-kind", "policy-kind", "missing",
      # or "ok" for the operand-of annotation on `obj`. "policy-kind" is a
      # network policy kind that is a custom resource, such as Cilium's.
      operandStatus =
        obj:
        let
          t = operandTarget obj;
        in
        if t == null then
          "absent"
        else if t.malformed or false then
          "malformed"
        else if !(isOperandKind t.group t.kind) then
          "wrong-kind"
        else if isPolicyKind t.group t.kind then
          "policy-kind"
        else if resourceIds ? "${t.group}/${t.kind}/${t.namespace}/${t.name}" then
          "ok"
        else
          "missing";
      operandCrPresent = obj: operandStatus obj == "ok";

      # Return the failure for an operand-of annotation whose status is not
      # "absent" or "ok".
      operandFailure =
        obj:
        let
          t = operandTarget obj;
          inherit (t) decl;
          ns = obj.metadata.namespace or "cluster-scoped";
          who = "${obj.kind} ${ns}/${obj.metadata.name}";
          inherit (t) group kind;
          status = operandStatus obj;
        in
        if status == "malformed" then
          {
            message = "${who} sets ${operandOfAnnotation}=${decl}, which is not in the form <group>/<Kind>/<name> or <group>/<Kind>/<namespace>/<name>.";
            fix = "Set ${operandOfAnnotation} to \"<group>/<Kind>/<name>\" for a resource in namespace '${ns}' (such as \"postgresql.cnpg.io/Cluster/db\" or \"apps/Deployment/runner\"), or \"<group>/<Kind>/<namespace>/<name>\" for a resource in another namespace.";
          }
        else if status == "policy-kind" then
          {
            # The change record for checking network policies. Earlier
            # releases accepted a network policy kind that is a custom
            # resource here.
            id = "K7410";
            message = "${who} sets ${operandOfAnnotation}=${decl}, but ${kind} is a network policy and does not create pods.";
            fix = "Set ${operandOfAnnotation} to the custom resource, built-in workload, or Ingress these pods run for (such as \"postgresql.cnpg.io/Cluster/db\" or \"apps/Deployment/runner\"), or remove ${operandOfAnnotation} if the policy selects a workload in this build.";
          }
        else if status == "wrong-kind" then
          {
            # The change record for the kind restriction. Earlier releases
            # accepted a target of any kind.
            id = "K9077";
            message = "${who} sets ${operandOfAnnotation}=${decl}, but ${kind} in ${
              if group == "" then "the core API group" else "API group '${group}'"
            } is not a custom resource, a built-in workload, or an Ingress.";
            fix = "Set ${operandOfAnnotation} to the custom resource, built-in workload (${builtins.concatStringsSep ", " workloadKinds.podKinds}), or Ingress these pods run for, including its API group (such as \"postgresql.cnpg.io/Cluster/db\", \"apps/Deployment/runner\", or \"networking.k8s.io/Ingress/web\").";
          }
        else
          {
            message = "${who} sets ${operandOfAnnotation}=${decl}, but that resource is not in namespace '${t.namespace}' in this build.";
            fix = "Check ${operandOfAnnotation} for a typo in the API group, kind, namespace, or name, or add that resource to namespace '${t.namespace}'. If the resource is in another namespace, write \"<group>/<Kind>/<namespace>/<name>\".";
          };

      # The fix line for a selector that matches no pod template.
      operandHint =
        ns:
        "If nothing in the build creates these pods (for example, pods started with kubectl), declare their labels in a package in namespace '${ns}' with `scope.createdPods { labels = { ... }; }`.\nIf an operator or controller creates these pods at runtime, set the ${operandOfAnnotation} annotation to \"<group>/<Kind>/<name>\". Name the custom resource or built-in workload in namespace '${ns}' that creates them, such as \"postgresql.cnpg.io/Cluster/db\" or \"apps/Deployment/runner\".";

      systemComponentSelectors = [
        { "k8s-app" = "kube-dns"; }
        { "k8s-app" = "coredns"; }
        { "component" = "kube-controller-manager"; }
        { "component" = "kube-scheduler"; }
        { "component" = "kube-apiserver"; }
        { "k8s-app" = "kube-proxy"; }
        { "component" = "etcd"; }
      ];

      isExemptService =
        svc:
        let
          selector = svc.spec.selector or { };
        in
        selector == { }
        || builtins.any (sc: mapMatches sc selector) systemComponentSelectors
        || operandCrPresent svc;

      # --- 1. ServiceAccount references ---

      saFailures = builtins.concatMap (
        w:
        let
          ns = w.metadata.namespace or "cluster-scoped";
        in
        builtins.concatMap (
          ref:
          let
            saName = ref.name;
          in
          if saName == "default" || hasResource "ServiceAccount" ns saName then
            [ ]
          else
            [
              {
                message = "${w.kind} ${ns}/${w.metadata.name} sets serviceAccountName '${saName}', which no ServiceAccount in namespace '${ns}' creates.";
                fix =
                  "Check '${saName}' for a typo, or add the ServiceAccount to the package and set serviceAccount = self.<part>; on the workload."
                  + "\nIf something outside Kix creates '${saName}', set serviceAccountName = kix.untrackedRef \"${saName}\"; or declare a kix.mkImport instance.";
              }
            ]
        ) (referencesOf "ServiceAccount" (_: true) w)
      ) workloads;

      # --- 2. RoleBinding/ClusterRoleBinding roleRef ---

      roleRefFailures =
        builtins.concatMap
          (
            binding:
            let
              ref = binding.roleRef or { };
              refKind = ref.kind or "";
              refName = ref.name or "";
              ns = binding.metadata.namespace or "cluster-scoped";
            in
            if hasResource refKind ns refName || externalRoleRef refName then
              [ ]
            else
              [
                {
                  message = "${binding.kind} ${ns}/${binding.metadata.name} references ${refKind} '${refName}', which no resource in this cluster creates.";
                  fix =
                    "Check '${refName}' for a typo, or add the ${refKind} to the package or cluster and reference its .out.name."
                    + "\nIf something outside Kix creates '${refName}', wrap the name in kix.untrackedRef \"${refName}\" or declare a kix.mkImport instance.";
                }
              ]
          )
          (
            builtins.filter (
              r:
              builtins.elem r.kind [
                "RoleBinding"
                "ClusterRoleBinding"
              ]
            ) resources
          );

      # Check ConfigMap volume mounts. Secret mounts are not checked here
      # because Secrets are often provisioned by external controllers.

      volumeRefFailures = builtins.concatMap (
        w:
        let
          ns = w.metadata.namespace or "cluster-scoped";
        in
        builtins.concatMap (
          ref:
          let
            cmName = ref.name;
          in
          if !(hasResource "ConfigMap" ns cmName) then
            [
              {
                message = "${w.kind} ${ns}/${w.metadata.name} mounts ConfigMap '${cmName}', which no resource in namespace '${ns}' creates.";
                fix =
                  "Check '${cmName}' for a typo, or add the ConfigMap to the package and mount it with kix.mount.configMap (or reference its .out.name)."
                  + "\nIf something outside Kix creates '${cmName}', wrap the name in kix.untrackedRef \"${cmName}\" (with by = <creator> when a resource in this build creates it at runtime).";
              }
            ]
          else
            [ ]
        ) (referencesOf "ConfigMap" (ref: ref.source == "volume") w)
      ) workloads;

      # --- 4. Service selector -> workload label matching ---

      serviceFailures = builtins.concatMap (
        svc:
        if isExemptService svc then
          [ ]
        else
          let
            selector = svc.spec.selector or { };
            ns = svc.metadata.namespace or "cluster-scoped";
            matchesAny =
              selectsPodsIn ns { matchLabels = selector; } || selectsRefPods ns { matchLabels = selector; };
          in
          if matchesAny then
            [ ]
          else if operandOf svc != null then
            [ (operandFailure svc) ]
          else
            [
              {
                message = "Service ${ns}/${svc.metadata.name} selector ${builtins.toJSON selector} matches no workload pod template in namespace '${ns}'.";
                fix = "Update spec.selector to match the target workload's pod labels, or build the Service with kix.service.fromWorkload.\n${operandHint ns}";
              }
            ]
      ) (builtins.filter (r: r.kind == "Service") resources);

      # --- 5. HPA scaleTargetRef ---

      hpaFailures = builtins.concatMap (
        hpa:
        let
          ref = hpa.spec.scaleTargetRef or { };
          refKind = ref.kind or "";
          refName = ref.name or "";
          ns = hpa.metadata.namespace or "cluster-scoped";
        in
        if hasResource refKind ns refName then
          [ ]
        else
          [
            {
              message = "HorizontalPodAutoscaler ${ns}/${hpa.metadata.name} targets ${refKind} '${refName}', which no resource in namespace '${ns}' creates.";
              fix =
                "Check scaleTargetRef.name ('${refName}') for a typo, or set name = <workload>.out.name; so it points to a workload in namespace '${ns}'."
                + "\nIf something outside Kix creates '${refName}', wrap the name in kix.untrackedRef \"${refName}\" or declare a kix.mkImport instance.";
            }
          ]
      ) (builtins.filter (r: r.kind == "HorizontalPodAutoscaler") resources);

      # --- 26. One autoscaler per workload ---
      # A HorizontalPodAutoscaler and a KEDA ScaledObject (which makes its own
      # HPA at runtime) on one target fight over spec.replicas. KEDA's webhook
      # refuses the pair only while it answers.

      autoscalers = builtins.filter (
        r:
        r.kind == "HorizontalPodAutoscaler"
        || (r.kind == "ScaledObject" && lib.hasPrefix "keda.sh/" (r.apiVersion or ""))
      ) resources;

      autoscalerTarget =
        r:
        let
          ref = r.spec.scaleTargetRef or { };
        in
        builtins.unsafeDiscardStringContext "${
          r.metadata.namespace or "cluster-scoped"
        }/${ref.kind or "Deployment"}/${ref.name or ""}";

      autoscalerFailures = lib.mapAttrsToList (
        target: rs:
        let
          names = map (r: "${r.kind} ${r.metadata.name}") rs;
        in
        {
          id = "K9704";
          message = "${builtins.concatStringsSep " and " names} target the same workload (${target}). Multiple autoscalers on one workload overwrite each other's replica count.";
          fix = "Keep only one autoscaler for ${target}. If you use a KEDA ScaledObject, KEDA creates its own HorizontalPodAutoscaler at runtime, so put any CPU or memory rules into cpu or memory triggers on the ScaledObject instead of adding a separate HorizontalPodAutoscaler.";
        }
      ) (lib.filterAttrs (_: rs: builtins.length rs > 1) (builtins.groupBy autoscalerTarget autoscalers));

      # Validate StatefulSet serviceName against a headless Service.
      # spec.serviceName must match a headless Service (clusterIP: None) in the
      # same namespace. A mismatch silently breaks per-pod DNS identity.
      serviceNameFailures =
        let
          headlessServiceNames = builtins.listToAttrs (
            builtins.concatMap (
              r:
              if r.kind == "Service" && (r.spec.clusterIP or "") == "None" then
                [
                  {
                    name = "${r.metadata.namespace or "cluster-scoped"}/${r.metadata.name}";
                    value = true;
                  }
                ]
              else
                [ ]
            ) resources
          );
        in
        builtins.concatMap (
          sts:
          let
            svcName = sts.spec.serviceName or null;
            ns = sts.metadata.namespace or "cluster-scoped";
          in
          if svcName == null || headlessServiceNames ? "${ns}/${svcName}" then
            [ ]
          else
            [
              "StatefulSet ${ns}/${sts.metadata.name} serviceName '${svcName}' does not match any headless Service (clusterIP: None) in the same namespace"
            ]
        ) (builtins.filter (r: r.kind == "StatefulSet") resources);

      # --- 7. No duplicate (kind, namespace, name) tuples ---

      duplicateFailures =
        let
          dups = lib.filterAttrs (_: es: builtins.length es > 1) (
            builtins.groupBy (e: resourceId e.r) entries
          );
          ownerNames = es: lib.unique (map (e: e.owner) (builtins.filter (e: e.owner != null) es));
          builtBy =
            es:
            let
              names = ownerNames es;
            in
            if names == [ ] then
              ""
            else if builtins.length names == 1 then
              " Built ${toString (builtins.length es)} times by instance ${builtins.head names}."
            else
              " Built by instances: ${builtins.concatStringsSep ", " names}.";
        in
        lib.mapAttrsToList (id: es: {
          message = "Duplicate resource: ${id}.${builtBy es}";
          fix =
            if builtins.length (ownerNames es) > 1 then
              "Remove one of these instances, or configure them to use different names for this resource. Two resources of the same kind cannot share a name in the same namespace (or anywhere in the cluster for cluster-scoped resources)."
            else
              "Give each resource of this kind a unique name.";
        }) dups;

      # --- 8. managed-by label ---

      managedByFailures = builtins.concatMap (
        r:
        if (r.metadata.labels."app.kubernetes.io/managed-by" or "") == "kix" then
          [ ]
        else
          [ "${r.kind} ${resourceId r} is missing app.kubernetes.io/managed-by=kix label" ]
      ) resources;

      # --- 9. Selector consistency ---
      # A workload's spec.selector must match its pod template labels,
      # otherwise the workload will never match its pods.

      selectorConsistencyFailures = builtins.concatMap (
        w:
        let
          selector = w.spec.selector or { };
          templateLabels = w.spec.template.metadata.labels or { };
          ns = w.metadata.namespace or "cluster-scoped";
        in
        if labelSelector.isEmpty selector || labelSelector.problems selector != [ ] then
          [ ]
        else if selectorMatches selector templateLabels then
          [ ]
        else
          [
            {
              message = "${w.kind} ${ns}/${w.metadata.name} spec.selector ${builtins.toJSON selector} does not match pod template labels ${builtins.toJSON templateLabels}. Kubernetes rejects a ${w.kind} whose selector does not match its pod template.";
              fix = "Update spec.template.metadata.labels or spec.selector on ${w.kind} ${ns}/${w.metadata.name} so spec.selector matches the pod template labels.";
            }
          ]
      ) (builtins.filter (r: builtins.elem r.kind workloadKinds.selectorKinds) resources);

      # --- 10. Ingress backend Service references ---
      # Every Ingress backend must reference a Service that exists in the same namespace.

      ingressFailures = builtins.concatMap (
        ing:
        let
          ns = ing.metadata.namespace or "cluster-scoped";
          ruleBackends = builtins.concatMap (
            rule:
            builtins.concatMap (
              path:
              let
                svcName = path.backend.service.name or null;
              in
              if svcName != null then [ svcName ] else [ ]
            ) (rule.http.paths or [ ])
          ) (ing.spec.rules or [ ]);
          defaultBackend =
            let
              svcName = ing.spec.defaultBackend.service.name or null;
            in
            if svcName != null then [ svcName ] else [ ];
          allBackends = lib.unique (ruleBackends ++ defaultBackend);
        in
        builtins.concatMap (
          svcName:
          if hasResource "Service" ns svcName then
            [ ]
          else
            [
              {
                message = "Ingress ${ns}/${ing.metadata.name} routes to Service '${svcName}', which no resource in namespace '${ns}' creates.";
                fix =
                  "Check '${svcName}' for a typo, or add the Service in namespace '${ns}' and reference its .out.name."
                  + "\nIf something outside Kix creates '${svcName}', wrap the name in kix.untrackedRef \"${svcName}\" or declare a kix.mkImport instance.";
              }
            ]
        ) allBackends
      ) (builtins.filter (r: r.kind == "Ingress") resources);

      # --- 11. Namespace existence ---
      # Every namespaced resource must have its Namespace in the manifest set.

      namespaceNames = builtins.listToAttrs (
        builtins.concatMap (
          r:
          if r.kind == "Namespace" then
            [
              {
                name = r.metadata.name;
                value = true;
              }
            ]
          else
            [ ]
        ) resources
      );

      # Report whether `ns` is a `_`-prefixed sentinel namespace for
      # cluster-level instances, which do not emit a Namespace resource.
      isSentinelNamespace = ns: lib.hasPrefix "_" ns;

      # Report whether `r` is the PackageInstance record of an instance under
      # a sentinel key. It sits in `cluster.recordNamespace`, which Kix
      # expects to exist and does not create.
      isSentinelRecord =
        r: r.kind == "PackageInstance" && isSentinelNamespace (r.spec.namespaceName or "");

      uniqueNamespaceFailures =
        let
          missingNs = lib.unique (
            builtins.concatMap (
              r:
              let
                ns = r.metadata.namespace or null;
              in
              if
                ns != null && !(isSentinelNamespace ns) && !(namespaceNames ? ${ns}) && !(isSentinelRecord r)
              then
                [ ns ]
              else
                [ ]
            ) resources
          );
        in
        map (ns: {
          message = "Namespace '${ns}' is used by resources in this build, but no Namespace '${ns}' resource is in the build.";
          fix = "Declare the namespace in your cluster definition:\n  namespaces.${ns} = { };";
        }) missingNs;

      # --- 12. Network policy pod selector matching ---
      # The pod selector of a NetworkPolicy (`spec.podSelector`) or a
      # CiliumNetworkPolicy (`endpointSelector`) should match at least one
      # workload's pod template labels or a ServiceRef selector. A policy over
      # pods that a controller creates at runtime names that controller's
      # resource with `kix.run/operand-of`, as checks 4 and 14 accept. An
      # unmatched policy is dead config.
      # A policy that a hook built (`kix.run/derived-by`) is skipped. It often selects
      # pods an operator or the platform creates, which have no template in
      # the build. Its selector is copied from a workload's selector (check 9
      # compares it with the pod template), from a Service's selector (check
      # 4), or from a source that no check compares with pods: a ServiceRef's
      # declared selector, a custom resource's operand selector
      # (`factBehavior.podSelector`, or `out.operandSelectors` an operator
      # package publishes), or a platform intent's `podSelector`, which names
      # pods outside Kix.

      # Return the key of a Cilium label without the `k8s:` or `any:` source
      # that Cilium accepts in front of a pod label.
      ciliumLabelKey = key: lib.removePrefix "any:" (lib.removePrefix "k8s:" key);

      # Report whether Cilium, and no pod template, sets the label `key`: a
      # label of another source (`reserved:host`), or one Cilium derives from
      # the pod's namespace or ServiceAccount.
      isCiliumOwnLabel =
        key:
        lib.hasInfix ":" key
        || lib.hasPrefix "io.kubernetes.pod.namespace" key
        || lib.hasPrefix "io.cilium.k8s." key;

      # Return the pod selectors of a network policy as
      # `{ selector; checkable; }`. `selector` is in the Kubernetes form.
      # `checkable` is false when the selector names a label Cilium sets
      # itself, which cannot be compared with a pod template.
      policySelectors =
        np:
        if np.kind == "NetworkPolicy" then
          [
            {
              selector = np.spec.podSelector or { };
              checkable = true;
            }
          ]
        else
          map
            (
              raw:
              let
                selector =
                  lib.optionalAttrs (builtins.isAttrs (raw.matchLabels or null)) {
                    matchLabels = lib.mapAttrs' (k: v: lib.nameValuePair (ciliumLabelKey k) v) raw.matchLabels;
                  }
                  // lib.optionalAttrs (builtins.isList (raw.matchExpressions or null)) {
                    matchExpressions = map (
                      e: if builtins.isAttrs e && e ? key then e // { key = ciliumLabelKey e.key; } else e
                    ) raw.matchExpressions;
                  };
                keys =
                  builtins.attrNames (selector.matchLabels or { })
                  ++ builtins.concatMap (e: lib.optional (builtins.isAttrs e && e ? key) e.key) (
                    selector.matchExpressions or [ ]
                  );
              in
              {
                inherit selector;
                checkable = !(builtins.any isCiliumOwnLabel keys);
              }
            )
            (
              builtins.filter builtins.isAttrs (
                map (spec: spec.endpointSelector or null) (
                  lib.optional (builtins.isAttrs (np.spec or null)) np.spec
                  ++ builtins.filter builtins.isAttrs (listOr (np.specs or null))
                )
              )
            );

      isNetworkPolicy =
        r: checkedPolicyGroups ? ${r.kind} && groupOf (r.apiVersion or "") == checkedPolicyGroups.${r.kind};

      networkPolicyFailures = builtins.concatMap (
        e:
        let
          np = e.r;
          ns = np.metadata.namespace or "cluster-scoped";
          decl = operandOf np;
          unmatched = builtins.filter (
            s:
            # An empty selector matches all pods in the namespace. Check 25
            # reports a malformed one.
            s.checkable
            && !(labelSelector.isEmpty s.selector)
            && labelSelector.problems s.selector == [ ]
            && !(selectsPodsIn ns s.selector || selectsRefPods ns s.selector)
          ) (policySelectors np);
          selector = (builtins.head unmatched).selector;
          selectorField = if np.kind == "NetworkPolicy" then "podSelector" else "endpointSelector";
        in
        if unmatched == [ ] || operandCrPresent np then
          [ ]
        else if decl != null then
          let
            failure = operandFailure np;
          in
          # Earlier releases did not check a CiliumNetworkPolicy or a policy
          # with the `kix.run/derived` label, so this failure is new to them.
          [ (failure // { id = failure.id or "K7410"; }) ]
        else
          [
            {
              # The change record for checking a CiliumNetworkPolicy and a
              # policy that carries the `kix.run/derived` label. Earlier
              # releases skipped both.
              id = "K7410";
              message = "${np.kind} ${ns}/${np.metadata.name}${instanceClause e.owner} ${selectorField} ${builtins.toJSON selector} matches no workload pod template in namespace '${ns}'.";
              fix =
                "Update spec.${selectorField} to match the target workload's pod labels."
                + "\n${operandHint ns} For a resource in another namespace, use \"<group>/<Kind>/<namespace>/<name>\". In a package, build the policy with kix.operandPolicy and set `operandOf`.";
            }
          ]
      ) (builtins.filter (e: isNetworkPolicy e.r && !e.hookBuilt) entries);

      # Validate that named Service targetPorts exist on at least one matched
      # workload container. Services that match no workload pod template in the
      # build are skipped because check 4 either reports them or exempts them as
      # operator-managed.

      portNameFailures = builtins.concatMap (
        svc:
        let
          selector = svc.spec.selector or { };
          ns = svc.metadata.namespace or "cluster-scoped";
          svcPorts = svc.spec.ports or [ ];
          namedTargetPorts = builtins.filter (
            p:
            let
              tp = p.targetPort or null;
            in
            tp != null && builtins.isString tp
          ) svcPorts;
          matchedWorkloads = builtins.filter (
            w: nsOf w == ns && mapMatches selector (getPodLabels w)
          ) workloads;
          containerPortNames = builtins.concatMap (
            w:
            builtins.concatMap (c: map (p: p.name or null) (c.ports or [ ])) ((getPodSpec w).containers or [ ])
          ) matchedWorkloads;
          portNameSet = builtins.listToAttrs (
            map (n: {
              name = n;
              value = true;
            }) (builtins.filter (n: n != null) containerPortNames)
          );
        in
        if selector == { } || namedTargetPorts == [ ] || matchedWorkloads == [ ] then
          [ ]
        else
          builtins.concatMap (
            p:
            let
              tp = p.targetPort;
            in
            if portNameSet ? ${tp} then
              [ ]
            else
              [
                "Service ${ns}/${svc.metadata.name} targetPort '${tp}' does not match any container port name in matched workloads"
              ]
          ) namedTargetPorts
      ) (builtins.filter (r: r.kind == "Service") resources);

      # Validate that each PodDisruptionBudget selector matches a
      # workload pod template, a ServiceRef selector, or the resource its
      # `operand-of` names.

      pdbFailures = builtins.concatMap (
        pdb:
        let
          selector = pdb.spec.selector or { };
          ns = pdb.metadata.namespace or "cluster-scoped";
          matchesAny = selectsPodsIn ns selector || selectsRefPods ns selector;
          decl = operandOf pdb;
        in
        if
          labelSelector.isEmpty selector
          || labelSelector.problems selector != [ ]
          || matchesAny
          || operandCrPresent pdb
        then
          [ ]
        else if decl != null then
          [ (operandFailure pdb) ]
        else
          [
            {
              message = "PodDisruptionBudget ${ns}/${pdb.metadata.name} selector ${builtins.toJSON selector} matches no workload pod template in namespace '${ns}'.";
              fix = "Update spec.selector to match the target workload's pod labels.\n${operandHint ns}";
            }
          ]
      ) (builtins.filter (r: r.kind == "PodDisruptionBudget") resources);

      # --- 15. Job pods are not Service endpoints ---
      # Reject Jobs whose pod labels match a Service selector in the same
      # namespace, which would route Service traffic to the Job pod while it
      # runs.

      jobEndpointFailures = builtins.concatMap (
        job:
        let
          ns = job.metadata.namespace or "cluster-scoped";
          podLabels = job.spec.template.metadata.labels or { };
          selecting = builtins.filter (
            svc:
            (svc.metadata.namespace or "cluster-scoped") == ns
            && (svc.spec.selector or { }) != { }
            && mapMatches (svc.spec.selector or { }) podLabels
          ) (builtins.filter (r: r.kind == "Service") resources);
        in
        map (
          svc:
          "Job ${ns}/${job.metadata.name} pod labels ${builtins.toJSON podLabels} satisfy Service ${ns}/${svc.metadata.name} selector ${builtins.toJSON svc.spec.selector}; the Service would route traffic to the Job pod"
        ) selecting
      ) (builtins.filter (r: r.kind == "Job") resources);

      # --- 16. kix.run/rerun is for Jobs ---
      # The deploy engine deletes and recreates resources annotated with
      # `kix.run/rerun`. Reject the annotation on non-Job resources, where
      # recreation would cause an outage.

      rerunFailures = builtins.concatMap (
        r:
        let
          ns = r.metadata.namespace or "cluster-scoped";
          value = r.metadata.annotations.${kixKeys.rerun} or null;
        in
        if value == null then
          [ ]
        else if r.kind != "Job" then
          [
            "${r.kind} ${ns}/${r.metadata.name} carries ${kixKeys.rerun}=${toString value}; the rerun rule applies to Jobs only"
          ]
        else if value != kixAnnotations.values.rerunOnChange then
          [
            "Job ${ns}/${r.metadata.name} carries ${kixKeys.rerun}=${toString value}; the supported value is \"${kixAnnotations.values.rerunOnChange}\""
          ]
        else
          [ ]
      ) resources;

      # --- 17. priorityClassName references ---
      # Admission rejects pods whose `priorityClassName` does not exist, leaving
      # the workload unscheduled. PriorityClass is cluster-scoped, and
      # Kubernetes provides `system-cluster-critical` and `system-node-critical`
      # by default.

      builtInPriorityClasses = [
        "system-cluster-critical"
        "system-node-critical"
      ];

      priorityClassFailures = builtins.concatMap (
        w:
        let
          podSpec = getPodSpec w;
          pcName = podSpec.priorityClassName or null;
          ns = w.metadata.namespace or "cluster-scoped";
        in
        if pcName == null || builtins.elem pcName builtInPriorityClasses then
          [ ]
        else if hasResource "PriorityClass" ns pcName then
          [ ]
        else
          [
            {
              message = "${w.kind} ${ns}/${w.metadata.name} sets priorityClassName '${pcName}', which no PriorityClass in this cluster creates. Kubernetes would reject its pods at admission.";
              fix =
                "Check '${pcName}' for a typo, or add the PriorityClass to the cluster and reference its .out.name."
                + "\nIf the cluster environment provides '${pcName}', wrap the name in kix.untrackedRef \"${pcName}\" or declare a kix.mkImport instance.";
            }
          ]
      ) workloads;

      # --- 18 & 21. Namespaced kinds and custom resource declarations ---

      inherit
        (validateCrds.checkCrds {
          inherit
            resources
            entries
            dependencyClosure
            ;
        })
        missingNamespaceFailures
        customResourceFailures
        ;

      # --- 19. PersistentVolumeClaim references ---
      # A pod that mounts a claim that does not exist stays Pending.

      claimFailures = builtins.concatMap (
        w:
        let
          ns = nsOf w;
        in
        builtins.concatMap (
          ref:
          let
            claim = ref.name;
          in
          if hasResource "PersistentVolumeClaim" ns claim then
            [ ]
          else
            [
              {
                message = "${w.kind} ${ns}/${w.metadata.name} mounts PersistentVolumeClaim '${claim}', which no resource in namespace '${ns}' creates. Its pods would stay Pending.";
                fix =
                  "Take a persistent-volume-claim instance as a package dependency and mount its .out.name (or kix.mount.pvc)."
                  + "\nIf an operator or the environment creates '${claim}', wrap the name in kix.untrackedRef \"${claim}\" (with by = <creator> when a resource in this build creates it) or declare a kix.mkImport instance.";
              }
            ]
        ) (referencesOf "PersistentVolumeClaim" (_: true) w)
      ) workloads;

      # --- 20. StorageClass references ---
      # A claim that names a StorageClass nobody creates stays Pending. Read
      # from PersistentVolumeClaims, StatefulSet volumeClaimTemplates, and
      # generic ephemeral volumes. Classes in operator custom resources (an
      # SGCluster's, a VMCluster's) are not read here.

      persistentVolumeClasses = builtins.listToAttrs (
        builtins.concatMap (
          r:
          let
            sc = r.spec.storageClassName or null;
          in
          if r.kind == "PersistentVolume" && sc != null then
            [
              {
                name = sc;
                value = true;
              }
            ]
          else
            [ ]
        ) resources
      );

      storageClassFailure =
        who: ns: sc:
        if
          sc == null || sc == "" || hasResource "StorageClass" ns sc || persistentVolumeClasses ? ${sc}
        then
          [ ]
        else
          [
            {
              message = "${who} requests StorageClass '${sc}', which no resource or import in this cluster provides. The claim would stay Pending.";
              fix =
                "If '${sc}' is provided by your cluster environment, declare it as an import in your cluster definition (include `roles = [ \"storageClasses\" ];` if it is the cluster's default class):"
                + "\n  instances.kube-system.platform-storage.package = kix.mkImport {"
                + "\n    kind = \"StorageClass\";"
                + "\n    apiVersion = \"storage.k8s.io/v1\";"
                + "\n    roles = [ \"storageClasses\" ];"
                + "\n    out = { name = \"${sc}\"; storageClassName = \"${sc}\"; };"
                + "\n  };"
                + "\nTo use the cluster's default StorageClass instead of hardcoding '${sc}', omit storageClassName on the claim (or read `<storageClasses>.out.storageClassName` from the package's `storageClasses` dependency)."
                + "\nIf something outside Kix provides '${sc}' and you want this build check to skip it without declaring an import, wrap the name in kix.untrackedRef \"${sc}\".";
            }
          ];

      storageClassFailures =
        builtins.concatMap (
          pvc: storageClassFailure (describe pvc) (nsOf pvc) (pvc.spec.storageClassName or null)
        ) (builtins.filter (r: r.kind == "PersistentVolumeClaim") resources)
        ++ builtins.concatMap (
          sts:
          builtins.concatMap (
            t:
            storageClassFailure
              "StatefulSet ${nsOf sts}/${sts.metadata.name} volumeClaimTemplate '${t.metadata.name or "unnamed"}'"
              (nsOf sts)
              (t.spec.storageClassName or null)
          ) (listOr (sts.spec.volumeClaimTemplates or [ ]))
        ) (builtins.filter (r: r.kind == "StatefulSet") resources)
        ++ builtins.concatMap (
          w:
          builtins.concatMap (
            vol:
            let
              t = vol.ephemeral.volumeClaimTemplate or null;
            in
            if t == null then
              [ ]
            else
              storageClassFailure
                "${w.kind} ${nsOf w}/${w.metadata.name} ephemeral volume '${vol.name or "unnamed"}'"
                (nsOf w)
                (t.spec.storageClassName or null)
          ) (listOr ((getPodSpec w).volumes or [ ]))
        ) workloads;

      # --- 22. Named Secret and ConfigMap keys ---

      keyFailures = validateKeys.checkKeyReads {
        inherit
          workloads
          byId
          importIds
          externalNames
          ;
      };

      # --- 23. One default per cluster ---
      # The apiserver accepts one PriorityClass with globalDefault. For
      # StorageClass and IngressClass, admission gives an object that names
      # no class the newest default, so two defaults in one build make the
      # result depend on apply order.

      defaultFailures =
        let
          owned = e: "${e.r.metadata.name or "unnamed"}${instanceClause e.owner}";
          # Kubernetes still treats a StorageClass with the beta annotation
          # as a default (IsDefaultAnnotation in pkg/apis/storage/util).
          annotated = keys: e: builtins.any (key: (e.r.metadata.annotations.${key} or null) == "true") keys;
          check =
            kind: isDefault: text:
            let
              defaults = builtins.filter (e: e.r.kind == kind && isDefault e) entries;
            in
            if builtins.length defaults < 2 then
              [ ]
            else
              [ (text (builtins.concatStringsSep ", " (map owned defaults))) ];
        in
        check "PriorityClass" (e: (e.r.globalDefault or false) == true) (
          names:
          "PriorityClasses ${names} all set globalDefault: true. The apiserver accepts one; set it on one class."
        )
        ++
          check "StorageClass"
            (annotated [
              "storageclass.kubernetes.io/is-default-class"
              "storageclass.beta.kubernetes.io/is-default-class"
            ])
            (
              names:
              "StorageClasses ${names} are all annotated as the default. Kubernetes gives a claim with no class the newest one, which here depends on apply order; annotate one."
            )
        ++ check "IngressClass" (annotated [ "ingressclass.kubernetes.io/is-default-class" ]) (
          names:
          "IngressClasses ${names} are all annotated as the default. Kubernetes gives an Ingress with no class the newest one, which here depends on apply order; annotate one."
        );

      # --- Collect all failures ---

      # --- 24. Jobs do not delete themselves ---
      # A Job that Kubernetes deletes after it finishes looks missing to every
      # comparison with the live cluster, so the operator and a baseline read
      # from the cluster would run it again. A finished Job stays until a
      # later build drops it, and prune deletes it then. A CronJob's
      # jobTemplate may keep the field: Kubernetes creates those Jobs.

      jobTtlFailures = map (
        job:
        let
          ns = job.metadata.namespace or "cluster-scoped";
        in
        "Job ${ns}/${job.metadata.name} sets ttlSecondsAfterFinished, so Kubernetes would delete it after it finishes and Kix would run it again on the next deploy. Remove ttlSecondsAfterFinished. Kix deletes the Job when a later build no longer contains it."
      ) (builtins.filter (r: r.kind == "Job" && (r.spec or { }) ? ttlSecondsAfterFinished) resources);

      # --- 25. Label selectors are well-formed ---
      # Report each selector that Kubernetes would reject, on the kinds whose
      # selectors the checks above, the scorecard rules, and the Helm ordering
      # read. `matches` treats such a selector as matching nothing.

      selectorPaths = {
        NetworkPolicy = "podSelector";
        PodDisruptionBudget = "selector";
        ServiceMonitor = "selector";
        PodMonitor = "selector";
        VMServiceScrape = "selector";
        VMPodScrape = "selector";
      }
      // lib.genAttrs workloadKinds.selectorKinds (_: "selector");

      selectorProblemFailures = builtins.concatMap (
        r:
        let
          field = selectorPaths.${r.kind};
          ns = r.metadata.namespace or "cluster-scoped";
        in
        map (problem: {
          message = "${r.kind} ${ns}/${r.metadata.name or "unnamed"} has an invalid label selector in spec.${field}: ${problem}";
        }) (labelSelector.problems (r.spec.${field} or { }))
      ) (builtins.filter (r: selectorPaths ? ${r.kind or ""}) resources);

      # --- 27. Every pod volume has a source ---
      # The apiserver rejects a volume with no source. Volumes are read as
      # they will render: normalization drops a source whose members are all
      # null, while a literal `{ }` stays.

      sourcelessVolumeFailures = builtins.concatMap (
        w:
        let
          rendered = normalize.normalizeValue (getPodSpec w).volumes or [ ];
          ns = w.metadata.namespace or "cluster-scoped";
        in
        map
          (v: {
            message = "${w.kind} ${ns}/${w.metadata.name} has volume '${v.name or "unnamed"}' with no source. The Kubernetes API server rejects volumes without a source.";
            fix =
              "Give the volume a source such as `emptyDir`, `configMap`, `secret`, or `persistentVolumeClaim`. "
              + "If you set a source whose fields were all `null`, Kix collapsed it to unset: "
              + "write a literal `{ }` for an intentionally empty source, or wrap helper output in `kix.keep`.";
          })
          (
            builtins.filter (v: builtins.isAttrs v && builtins.attrNames (removeAttrs v [ "name" ]) == [ ]) (
              listOr rendered
            )
          )
      ) workloads;

      # --- 28. Every resource a role grants exists ---
      # `eval/validate-rbac.nix` owns the check and its warnings.

      rbacFailures =
        (validateRbac.findings {
          inherit manifests owners;
          sources = if rbacSources == null then map (_: { }) manifests else rbacSources;
        }).failures;

      # --- 29. Custom resources match their CRD's schema ---
      # `eval/validate-schema.nix` owns the check.

      customResourceSchemaFailures = schemaFailures {
        inherit entries;
        definitions = crdDefinitions;
      };

      # Return the failures of one check, each with the check's name.
      named =
        check:
        map (
          f:
          (if builtins.isString f then { message = f; } else f)
          // {
            rule = "validation.${check}";
          }
        );

      allFailures =
        named "serviceAccountExists" saFailures
        ++ named "roleRefExists" roleRefFailures
        ++ named "configMapVolumeExists" volumeRefFailures
        ++ named "serviceSelectsPods" serviceFailures
        ++ named "autoscalerTargetExists" hpaFailures
        ++ named "singleAutoscaler" autoscalerFailures
        ++ named "statefulSetServiceExists" serviceNameFailures
        ++ named "uniqueResources" duplicateFailures
        ++ named "hasManagedByLabel" managedByFailures
        ++ named "selectorMatchesTemplate" selectorConsistencyFailures
        ++ named "ingressBackendExists" ingressFailures
        ++ named "namespaceExists" uniqueNamespaceFailures
        ++ named "networkPolicySelectsPods" networkPolicyFailures
        ++ named "servicePortNameExists" portNameFailures
        ++ named "disruptionBudgetSelectsPods" pdbFailures
        ++ named "noServiceSelectsJob" jobEndpointFailures
        ++ named "validRerunAnnotation" rerunFailures
        ++ named "priorityClassExists" priorityClassFailures
        ++ named "namespaceSet" missingNamespaceFailures
        ++ named "persistentVolumeClaimExists" claimFailures
        ++ named "storageClassExists" storageClassFailures
        ++ named "customResourceHasDefinition" customResourceFailures
        ++ named "namedKeyExists" keyFailures
        ++ named "singleDefaultClass" defaultFailures
        ++ named "noJobTtl" jobTtlFailures
        ++ named "validLabelSelector" selectorProblemFailures
        ++ named "volumeHasSource" sourcelessVolumeFailures
        ++ named "rbacResourceExists" rbacFailures
        ++ named "customResourceMatchesSchema" customResourceSchemaFailures;
    in
    allFailures;
}
