# Model something Kix does not deploy as an instance (`kix.mkImport`): an
# externally managed service, a platform component, or a flavor's platform
# import. An import has a marker in place of objects, which the CLI checks
# exists and never writes.
#
# `mkImportScope` takes its names from `scope/default.nix` and fails on each it
# does not implement, naming the import. `evaluateImportInstance` replaces each
# `ref.<ns>.<instance>` in an import's `out` with that instance, and adds its
# root to the marker's `extraDeps`, which is how an import carries a
# credentials Secret.

{
  lib,
  k8s,
  rbac,
  kixlib,
  helpers,
  mkScope,
  evaluateInstanceConfig,
  buildEntriesOf,
  discoverBuildDeps,
  callBuild,
}:

let
  inherit (import ../core/error.nix { inherit lib; }) fail failFor;
  registry = import ../rules/registry.nix { inherit lib; };
  meta = import ../meta.nix { inherit lib; };
  packageLib = import ../core/package.nix { inherit lib; };
  kixAnnotations = import ../core/annotations.nix;
  kixKeys = kixAnnotations.keys;
  inherit (k8s)
    clusterScoped
    mkResource
    mkImportResource
    ;
in

rec {
  mkImport =
    {
      from ? null,
      out ? { },
      kind ? null,
      apiVersion ? null,
      # Namespace of the object this import stands for, when it is not the
      # namespace of the import instance. A platform can refuse writes to the
      # object's namespace, so the instance can live elsewhere and still name
      # it. null means the instance's own namespace.
      namespace ? null,
      # What a deploy waits for before it writes the objects that use this
      # import. null waits until the object is ready, which for a Service
      # means that a pod behind it takes traffic. "existence" asks only that
      # the object exists, for one whose outage must not hold back a deploy.
      waitFor ? null,
      # Roles that this environment-provided service fulfills. A managed
      # instance declaring the same role takes precedence over the import. Each
      # role name also acts as a dependency-resolution alias.
      roles ? [ ],
      # CustomResourceDefinitions installed by the environment, each given as
      # `scope.mkCRDRef` arguments without `installedBy`. Each entry populates
      # `out.crds.<kind>` for `scope.mkCR` consumers and emits a CRD marker
      # while the import is active.
      crds ? [ ],
      # Whether dependency resolution offers this import to consumers in
      # every namespace ("cluster") or in its own namespace only
      # ("namespace"). An environment-provided service is normally shared,
      # so the default is "cluster".
      scope ? "cluster",
      # Annotation domains that something in the environment reads, such as
      # "eks.amazonaws.com" for the EKS pod identity webhook. The scorecard's
      # annotation-ownership rule accepts annotations under them on any
      # instance, with no dependency on this import.
      annotationDomains ? [ ],
      # For an import that claims the `dns` role: where pods send DNS
      # queries (`core/dns-peers.nix`), or null for the kube-dns pods in
      # kube-system.
      dnsPeers ? null,
    }:
    {
      _type = "kix-import";
      inherit
        from
        out
        kind
        apiVersion
        namespace
        waitFor
        crds
        ;
      meta = {
        inherit roles scope annotationDomains;
      }
      // lib.optionalAttrs (dnsPeers != null) { inherit dnsPeers; };
    };

  mkImportScope =
    {
      instanceName,
      namespaceName,
      namespaceResource,
      clusterLabels ? { },
      clusterDomain,
    }:
    let
      selectorLabels = {
        "app.kubernetes.io/name" = instanceName;
        "app.kubernetes.io/instance" = instanceName;
      };
      mkRes =
        ns:
        {
          labels ? { },
          ...
        }@args:
        mkImportResource (
          removeAttrs args [ "labels" ]
          // {
            inherit clusterDomain;
            namespace = ns;
            labels =
              clusterLabels
              // {
                "app.kubernetes.io/instance" = instanceName;
                "app.kubernetes.io/managed-by" = "kix";
              }
              // labels;
          }
        );

      mkServiceRefImport =
        {
          name,
          selector,
          ports,
          labels ? { },
          requires ? [ ],
        }:
        let
          # Attach an endpoint fact token so import-mode service refs
          # participate in network dependency detection without a store
          # resource.
          # `imported` tells the netpol plugin that Kix does not deploy the
          # pods.
          endpointFactCtx = k8s.facts.mkFact "endpoint" {
            inherit name selector ports;
            namespace = namespaceName;
            imported = true;
          };
          attachConnectCtx = value: builtins.appendContext (toString value) endpointFactCtx;
        in
        {
          factTokens = {
            endpoint = endpointFactCtx;
          };
          out = {
            inherit selector ports labels;
            inherit name;
            fqdn = attachConnectCtx "${name}.${namespaceName}.svc.${clusterDomain}";
            port = attachConnectCtx (toString (builtins.head ports).port);
          };
        };
      mkSecretRefImport =
        {
          name,
          keys,
          type ? "Opaque",
          requires ? [ ],
          reflect ? false,
        }:
        {
          out = {
            inherit name;
          }
          // k8s.mkSecretHelpers {
            inherit name keys type;
            namespace = namespaceName;
            attachCtx = v: v;
            reflected = reflect;
          };
        };

      # Build a stub workload for import mode that exposes `rawSelector` and
      # `rawManifest` without sealing or emitting a Kubernetes resource.
      # Packages derived via `mkImport { from = ...; }` evaluate their workload
      # builders when `kix.service.fromWorkload` reads the workload's selector
      # and container ports to construct the root Service's `out`.
      mkWorkloadImport =
        apiVersion: kind: args:
        let
          spec = args.spec or { };
          templateMeta =
            if kind == "CronJob" then
              spec.jobTemplate.spec.template.metadata or { }
            else
              spec.template.metadata or { };
          selector =
            spec.selector.matchLabels or templateMeta.labels or (fail {
              message = "Import instance '${instanceName}': ${kind} '${args.name or "?"}' has no spec.selector.matchLabels and no pod template labels.";
              fix = "Use scope.selectorLabels.";
            });
          ref = mkRes namespaceResource (
            {
              inherit apiVersion kind spec;
              name = args.name or (fail "Import instance '${instanceName}': ${kind} needs a name");
              labels = args.labels or { };
            }
            // lib.optionalAttrs (args ? annotations) { inherit (args) annotations; }
            // lib.optionalAttrs (args ? outputs) { inherit (args) outputs; }
          );
        in
        ref
        // {
          rawSelector = selector;
          rawManifest = {
            inherit apiVersion kind spec;
            metadata = {
              name = args.name;
              namespace = namespaceName;
              labels = args.labels or { };
            };
          };
        };

      instance = helpers.instKey namespaceName instanceName;

      # Every name the package scope offers. The import scope implements
      # some of them and refuses the rest with an error that names the
      # import and the scope attribute.
      packageScopeNames = builtins.attrNames (mkScope {
        inherit
          instanceName
          namespaceName
          namespaceResource
          clusterDomain
          ;
      });
      unsupported =
        name:
        fail {
          inherit instance;
          message = "The package in 'from' uses scope.${name}, which kix.mkImport does not support, so Kix cannot build this import from that package.";
          fix =
            "Remove 'from' and set 'out' directly:"
            + "\n  kix.mkImport { out = { <field> = \"...\"; }; }"
            + "\nIf this service provides CRDs already installed in the cluster, list them in kix.mkImport { crds = [ ... ]; }.";
        };

      scope = lib.genAttrs packageScopeNames unsupported // {
        inherit instanceName namespaceName selectorLabels;
        fail = failFor {
          inherit instance;
          ruleProblem = registry.ruleProblem { };
        };
        labelStyle = "kix";
        namespace = namespaceResource;
        mkResource = mkRes namespaceResource;
        mkClusterResource = mkRes clusterScoped;
        mkCR = _crd: args: scope.mkResource args;
        mkDeployment = mkWorkloadImport "apps/v1" "Deployment";
        mkStatefulSet = mkWorkloadImport "apps/v1" "StatefulSet";
        mkDaemonSet = mkWorkloadImport "apps/v1" "DaemonSet";
        mkJob = mkWorkloadImport "batch/v1" "Job";
        mkCronJob = mkWorkloadImport "batch/v1" "CronJob";
        mkServiceRef = mkServiceRefImport;
        mkSecretRef = mkSecretRefImport;
        inherit rbac;
      };
    in
    scope;

  # Validate `extraDeps` on every declared instance, active or inactive, before
  # evaluating instances. Reject non-empty `extraDeps` on managed instances,
  # entries that are neither resources nor `ref` pointers, self-references, and
  # references to undeclared instances. Target activation is checked when the
  # import marker is built.
  checkExtraDeps =
    { instances, mergedInstances }:
    let
      describe =
        v:
        if builtins.isAttrs v then
          "an attribute set with keys ${builtins.concatStringsSep ", " (builtins.attrNames v)}"
        else
          builtins.typeOf v;

      checkEntry =
        nsName: instName: entry:
        let
          instance = helpers.instKey nsName instName;
        in
        if builtins.isAttrs entry && (entry._type or "") == "kix-ref" then
          let
            refText = "ref.${entry.namespace}.${entry.instanceName}";
          in
          if entry.namespace == nsName && entry.instanceName == instName then
            fail {
              inherit instance;
              message = "extraDeps names ${refText}, the import itself. An import cannot depend on itself.";
              fix = "Remove ${refText} from instances.${nsName}.${instName}.extraDeps.";
            }
          else if !((mergedInstances.${entry.namespace} or { }) ? ${entry.instanceName}) then
            fail {
              inherit instance;
              message = "extraDeps lists ${refText}, which is not a declared instance. '${entry.instanceName}' is in availablePackages, and a ref pointer in extraDeps does not create it automatically.";
              fix =
                "Declare the instance in your cluster definition:"
                + "\n  instances.${entry.namespace}.${entry.instanceName}.package = packages.<package>;";
            }
          else
            null
        else if builtins.isAttrs entry && (entry._type or "") == "k8s-resource" then
          null
        else
          fail {
            inherit instance;
            message = "extraDeps contains ${describe entry}, which is neither a resource nor a ref.<namespace>.<instance> pointer.";
            fix = "Pass only resources or ref.<namespace>.<instance> pointers in instances.${nsName}.${instName}.extraDeps.";
          };

      checkInstance =
        nsName: instName: instCfg:
        let
          entries = instCfg.extraDeps or [ ];
        in
        if entries == [ ] then
          null
        else if !(packageLib.isImport instCfg.package) then
          fail {
            instance = helpers.instKey nsName instName;
            message = "extraDeps is set, and this instance is not a kix.mkImport. Instance-level extraDeps orders only kix.mkImport instances.";
            fix = "Remove instances.${nsName}.${instName}.extraDeps, and set `requires` or `extraDeps` on the `scope.mk*` resource builder call in the package instead.";
          }
        else
          builtins.foldl' (acc: e: builtins.seq (checkEntry nsName instName e) acc) null entries;
    in
    lib.foldlAttrs (
      acc: nsName: nsInsts:
      lib.foldlAttrs (
        acc: instName: instCfg:
        builtins.seq (checkInstance nsName instName instCfg) acc
      ) acc nsInsts
    ) null instances;

  evaluateImportInstance =
    {
      instanceName,
      namespaceName,
      instCfg,
      namespaceResource,
      clusterLabels,
      clusterConfig ? { },
      # Evaluated cluster instances and their activation predicate, used by
      # `extraDeps` to read `root` from referenced instances.
      allInstances,
      isInstanceActive,
      ...
    }:
    let
      importDef = instCfg.package;
      targetNamespace = importDef.namespace or null;

      # Report an error about this import, naming it in the record's
      # `instance` field.
      failHere = failFor { instance = helpers.instKey namespaceName instanceName; };

      derived =
        if importDef.from != null then
          let
            importScope = mkImportScope {
              inherit (clusterConfig) clusterDomain;
              inherit instanceName clusterLabels;
              # The address and the network policy follow the object this
              # import stands for, which can be in another namespace.
              namespaceName = if targetNamespace == null then namespaceName else targetNamespace;
              namespaceResource = if targetNamespace == null then namespaceResource else targetNamespace;
            };

            depArgNames = builtins.attrNames (
              removeAttrs (packageLib.argsOf importDef.from) packageLib.systemArgNames
            );
            mkDepProxy =
              depName:
              failHere {
                message = "kix.mkImport { from = ...; } tried to read dependency '${depName}' while deriving 'out' from the package. Imports represent external services and do not resolve package dependencies.";
                fix =
                  "Set the output fields that depend on '${depName}' directly in instances.${namespaceName}.${instanceName}.package:"
                  + "\n  kix.mkImport { from = ...; out = { <field> = \"...\"; }; }"
                  + "\nIf you know all output fields, omit 'from' and write `kix.mkImport { out = { ... }; }`.";
              };
            nullDeps = builtins.listToAttrs (
              map (name: {
                inherit name;
                value = mkDepProxy name;
              }) depArgNames
            );
            # Pass `availability = "none"` so availability-mapped option
            # defaults evaluate cleanly when building the import's `out`.
            raw = packageLib.call {
              package = importDef.from;
              scope = importScope;
              kix = kixlib;
              availability = "none";
              extraArgs = nullDeps;
            };

            evaluatedConfig = evaluateInstanceConfig {
              packageOptions = raw.options or { };
              packageConfig = raw.config or { };
              packageConfigFile = "package config of ${namespaceName}/${instanceName}";
              inherit
                instCfg
                clusterConfig
                namespaceName
                instanceName
                ;
            };

            # Evaluate build entries with the import scope, `availability = "none"`,
            # empty `deps`, and throwing proxies for named dependencies. Part
            # overlays do not apply to imports.
            buildDepProxies = lib.mapAttrs (name: _: mkDepProxy name) (discoverBuildDeps raw.build);
            callBuildFn =
              self:
              callBuild {
                inherit self clusterConfig lib;
                config = evaluatedConfig;
                scope = importScope;
                kix = kixlib;
                deps = { };
                availability = "none";
              } buildDepProxies;
            parts = lib.fix (
              self:
              builtins.foldl' (
                acc: fn:
                helpers.mergeCollide {
                  fail = failHere;
                  error = names: {
                    message = "In the package passed to `mkImport.from`, multiple `build` entries define the same part (${names}).";
                    fix = "Give each part in that package's `build` list a unique name.";
                  };
                } acc (callBuildFn self fn)
              ) { } (buildEntriesOf raw.build)
            );

            rawRoot =
              parts.root or (failHere {
                message = "The package passed to `mkImport.from` does not define a `root` part in `build`, so Kix cannot derive `out` from it.";
                fix = "Return a `root` part from that package's `build`, or remove `from` and set `out = { ... };` directly on `kix.mkImport`.";
              });
            rootRes =
              if rawRoot ? resource then
                rawRoot.resource
              else if rawRoot ? _type then
                rawRoot
              else
                failHere {
                  message = "In the package passed to `mkImport.from`, `build.root` is neither a Kix resource nor `{ resource = ...; ... }`, so Kix cannot derive `out` from it.";
                  fix = "Set `root` in that package's `build` to a resource (such as `self.service`) or `{ resource = ...; out = { ... }; }`, or remove `from` and set `out` directly on `kix.mkImport`.";
                };
          in
          {
            out = (rootRes.out or { }) // importDef.out;
            hints =
              lib.optionalAttrs (rootRes.kind or "" != "") {
                kind = rootRes.kind;
              }
              // lib.optionalAttrs (rootRes.apiVersion or "" != "") {
                apiVersion = rootRes.apiVersion;
              }
              // lib.optionalAttrs (importDef.kind != null) {
                kind = importDef.kind;
              }
              // lib.optionalAttrs (importDef.apiVersion != null) {
                apiVersion = importDef.apiVersion;
              };
          }
        else
          {
            out = importDef.out;
            hints =
              lib.optionalAttrs (importDef.kind != null) {
                kind = importDef.kind;
              }
              // lib.optionalAttrs (importDef.apiVersion != null) {
                apiVersion = importDef.apiVersion;
              };
          };

      # Return the marker annotation for `waitFor`. The deploy looks for the
      # object by kind, API version, and name, so without them there is no
      # wait to shorten.
      waitForAnnotation =
        let
          waitFor = importDef.waitFor or null;
          named = derived.hints ? kind && derived.hints ? apiVersion && derived.out ? name;
        in
        if waitFor == null then
          { }
        else if waitFor != "existence" then
          failHere {
            message = "`waitFor` on `kix.mkImport` takes only \"existence\", but got ${builtins.toJSON waitFor}.";
            fix = "Set `waitFor = \"existence\";`, or remove it so that a deploy waits until the object is ready.";
          }
        else if !named then
          failHere {
            message = "`waitFor` is set on this `kix.mkImport`, which does not name an object, so a deploy waits for nothing.";
            fix = "Set `from`, or `kind`, `apiVersion`, and `out.name`, to name the object. If the deploy need not look for it, remove `waitFor`.";
          }
        else
          { ${kixKeys.importWaitFor} = waitFor; };

      crdHandleArgs = [
        "group"
        "kind"
        "plural"
        "version"
        "servedVersions"
        "crdScope"
        "factBehavior"
        "readiness"
        "usesAtLeast"
        "holdsData"
        "replaceOnChange"
        "definition"
      ];
      checkCrdEntry =
        entry:
        let
          unknown = builtins.attrNames (removeAttrs entry crdHandleArgs);
          missing = builtins.filter (k: !(entry ? ${k})) [
            "group"
            "kind"
            "plural"
          ];
        in
        if !builtins.isAttrs entry then
          failHere {
            message = "Each entry in `mkImport` `crds` must be an attribute set, but got ${builtins.typeOf entry}.";
            fix = "Write each `crds` entry as `{ group = \"...\"; kind = \"...\"; plural = \"...\"; version = \"...\"; }`.";
          }
        else if missing != [ ] then
          failHere {
            message = "An entry in `mkImport` `crds` is missing required field(s): ${builtins.concatStringsSep ", " missing}.";
            fix = "Give group, kind, plural, and version as the CustomResourceDefinition declares them.";
          }
        else if unknown != [ ] then
          failHere {
            message = "Entry ${entry.group}/${entry.kind} in `mkImport` `crds` sets unsupported attribute(s): ${builtins.concatStringsSep ", " unknown} (`mkImport` represents CRDs already installed in the cluster, so `installedBy` is not supported).";
            fix = "Use only these keys: ${builtins.concatStringsSep ", " crdHandleArgs}.";
          }
        else
          entry;
      mkCrdHandle = k8s.mkCRDRefHandle {
        mkResource =
          args:
          mkResource (
            args
            // {
              namespace = namespaceResource;
              labels = clusterLabels // {
                "app.kubernetes.io/instance" = instanceName;
                "app.kubernetes.io/managed-by" = "kix";
              };
            }
          );
        inherit instanceName namespaceName;
        fail = failHere;
        site = "mkImport crds";
        requireController = false;
      };

      crdEntries =
        let
          entries =
            if builtins.isList importDef.crds then
              map checkCrdEntry importDef.crds
            else
              failHere {
                message = "`crds` on `kix.mkImport` must be a list of CRD attribute sets, but got ${builtins.typeOf importDef.crds}.";
                fix = "Pass a list such as `crds = [ { group = \"...\"; kind = \"...\"; plural = \"...\"; version = \"...\"; } ];`.";
              };
          kinds = map (e: e.kind) entries;
          repeated = lib.unique (builtins.filter (k: lib.count (x: x == k) kinds > 1) kinds);
        in
        if repeated == [ ] then
          entries
        else
          failHere {
            message = "`crds` on `kix.mkImport` lists kind ${builtins.concatStringsSep ", " repeated} more than once, and `out.crds` can only expose one CRD per kind.";
            fix = "Keep one entry for each kind.";
          };
      crdHandleList = map (entry: {
        inherit (entry) kind;
        handle = mkCrdHandle entry;
      }) crdEntries;
      crdHandles = builtins.foldl' (
        acc: h:
        helpers.mergeCollide {
          fail = failHere;
          error = names: {
            message = "`crds` on `kix.mkImport` declares kind ${names}, which is already defined in `out.crds` (from `from` or `out`).";
            fix = "Remove the ${names} entry from `crds` on this `kix.mkImport` if the definition in `out.crds` is sufficient, or omit `from` and declare the import's `out` and `crds` directly.";
          };
        } acc { ${h.kind} = h.handle; }
      ) (derived.out.crds or { }) crdHandleList;

      isRef = v: builtins.isAttrs v && (v._type or "") == "kix-ref";
      isPlainAttrs = v: builtins.isAttrs v && !(v ? _type);

      # Return the instance a `ref` in `out` names. An import has no
      # dependency resolution, so `ref` is how its `out` carries another
      # instance, such as the Secret that holds a login. A ref does not
      # activate an optional target.
      resolveOutRef =
        path: entry:
        let
          refText = "ref.${entry.namespace}.${entry.instanceName}";
        in
        if entry.namespace == namespaceName && entry.instanceName == instanceName then
          failHere {
            message = "out.${path} points to ${refText}, which is this import instance itself.";
            fix = "Point out.${path} at another instance, or remove it.";
          }
        else if isInstanceActive entry.namespace entry.instanceName then
          allInstances.${entry.namespace}.${entry.instanceName}
        else
          failHere {
            message = "out.${path} references ${refText}, which is either undeclared or inactive (`optional = true`). References inside an import's `out` do not activate optional instances.";
            fix = "Declare it under instances.${entry.namespace}.${entry.instanceName}, or set optional = false on it.";
          };

      # Replace each ref in `out`, at any depth of plain attribute sets.
      resolveOutRefs =
        path: v:
        if isRef v then
          resolveOutRef path v
        else if isPlainAttrs v then
          lib.mapAttrs (k: resolveOutRefs (if path == "" then k else "${path}.${k}")) v
        else
          v;

      # Collect the refs the cluster definition wrote in `out`, so the
      # import's marker waits for each target at deploy time.
      outRefTargets =
        let
          collect =
            path: v:
            if isRef v then
              [ (resolveOutRef path v).root ]
            else if isPlainAttrs v then
              lib.concatLists (lib.mapAttrsToList (k: collect (if path == "" then k else "${path}.${k}")) v)
            else
              [ ];
        in
        collect "" importDef.out;

      out = resolveOutRefs "" (
        derived.out // lib.optionalAttrs (crdEntries != [ ]) { crds = crdHandles; }
      );

      # Resolve an `extraDeps` entry to a resource. `checkExtraDeps` already
      # validated the entry shape, so a `ref` pointer resolves to the target
      # instance's `root` PackageInstance marker without activating optional
      # targets.
      resolveExtraDep =
        entry:
        if (entry._type or "") == "kix-ref" then
          if isInstanceActive entry.namespace entry.instanceName then
            allInstances.${entry.namespace}.${entry.instanceName}.root
          else
            failHere {
              message = "extraDeps references ref.${entry.namespace}.${entry.instanceName}, which is an inactive optional instance (`optional = true`). References in `extraDeps` do not activate optional instances, so this import would wait at deploy time for an instance that Kix does not deploy.";
              fix = "Set optional = false on instances.${entry.namespace}.${entry.instanceName}, or remove the entry.";
            }
        else
          entry;

      instanceExtraDeps = map resolveExtraDep (instCfg.extraDeps or [ ]) ++ outRefTargets;

      markerResource = mkResource {
        apiVersion = kixAnnotations.apiVersion;
        kind = "PackageInstance";
        name = instanceName;
        namespace = namespaceResource;
        extraDeps = instanceExtraDeps;
        annotations = {
          ${kixKeys.mode} = "import";
        }
        // lib.optionalAttrs (derived.out ? name) {
          ${kixKeys.importName} = derived.out.name;
        }
        // lib.optionalAttrs (derived.out ? fqdn) {
          ${kixKeys.importFqdn} = derived.out.fqdn;
        }
        // lib.optionalAttrs (derived.hints ? kind) {
          ${kixKeys.importKind} = derived.hints.kind;
        }
        // lib.optionalAttrs (derived.hints ? apiVersion) {
          ${kixKeys.importApiVersion} = derived.hints.apiVersion;
        }
        //
          lib.optionalAttrs ((importDef.namespace or null) != null && importDef.namespace != namespaceName)
            {
              ${kixKeys.importNamespace} = importDef.namespace;
            }
        // waitForAnnotation;
        labels = clusterLabels // {
          "app.kubernetes.io/instance" = instanceName;
          "app.kubernetes.io/managed-by" = "kix";
        };
        extra.spec = {
          inherit instanceName namespaceName;
          mode = "import";
        };
      };
    in
    {
      _type = "k8s-instance";
      _isImport = true;
      _packageInstance = markerResource;
      _hookResources = map (h: h.handle) crdHandleList;
      root = markerResource;
      # An import has no parts. Its marker is the resource a dependent
      # orders after.
      _deployRoot = markerResource;
      raw = { };
      inherit out;
      _meta = {
        inherit instanceName namespaceName;
        namespace = namespaceName;
        aliases = if (instCfg.aliases or null) == null then [ ] else instCfg.aliases;
        version = meta.instanceVersion {
          inherit instCfg;
          packageOut = out;
          packageMeta = { };
        };
      };
    };
}
