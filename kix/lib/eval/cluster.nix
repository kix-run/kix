# Build a cluster (`buildCluster`). It evaluates the cluster modules, adds the
# automatic instances, resolves every dependency in phase 1, and runs two
# fixpoints: the config of every instance (`instanceEvaluations`), then every
# instance (`clusterInstances`). It then runs the cluster processors and the
# scorecard, collects the diagnostics, and builds the Activation and the
# activation index.
#
# `checks` holds every check that nothing else forces, in a fixed order, so
# that of two failing checks the same one is reported first. The failed
# assertions come last, together in one error. The checks themselves live in
# `checks/`, one file each, as functions of what they read.
#
# `onlyActive` and `isImportAt` are the one test for an active instance and for
# an import. The cluster's DNS is the provider of the `dns` role
# (`dnsProvider`), which `clusterCtx` passes to every instance.

{
  lib,
  k8s,
  meta,
  kixlib,
  helpers,
  scorecard,
  validate,
  hooks,
  roles,
  mkNamespace,
  computeAutoInstances,
  peekMetas,
  peekAvailableMetas,
  possibleInstanceNames,
  normalizeAvailablePackages,
  buildResolutionIndex,
  callPackagePhase1,
  discoverBuildDeps,
  resolveDeps,
  buildConfigInjections,
  checkRefTargets,
  checkDepsKeys,
  evaluateInstanceModules,
  instancePinsLib,
  evaluateInstance,
  packageInputs,
  mkImport,
  checkExtraDeps,
  consumersMod,
  # The flake that defines these clusters (its `self`), or null when omitted.
  # Image sources record file paths relative to this flake.
  self,
}:

let
  inherit (import ../core/error.nix { inherit lib; })
    fail
    warningFor
    named
    ;
  registry = import ../rules/registry.nix { inherit lib; };
  packageLib = import ../core/package.nix { inherit lib; };
  inherit (helpers)
    instKey
    instKeyOf
    parseInstKey
    pathKey
    dedupeByPath
    ;
  packageWarnings = import ../core/package-warnings.nix { inherit lib; };
  dnsPeersLib = import ../core/dns-peers.nix { inherit lib; };
  availabilityChecks = import ./availability.nix { inherit lib; };
  kixKeys = (import ../core/annotations.nix).keys;
  surface = import ../surface.nix { inherit lib; };
  clusterChecks = {
    approveOnly = import ./checks/approve-only.nix { inherit lib; };
    factBehavior = import ./checks/fact-behavior.nix { inherit lib k8s; };
    claims = import ./checks/claims.nix { inherit lib; };
    holdsData = import ./checks/holds-data.nix { inherit lib k8s; };
    instancePins = import ./checks/instance-pins.nix { inherit lib; };
    kubernetesVersion = import ./checks/kubernetes-version.nix { inherit lib; };
    podSecurity = import ./checks/pod-security.nix { inherit lib; };
    quota = import ./checks/quota.nix { inherit lib k8s; };
    sharedObjects = import ./checks/shared-objects.nix { inherit lib; };
    untrackedRefs = import ./checks/untracked-refs.nix { inherit lib k8s; };
  };
in
{
  buildCluster =
    {
      # The cluster's name. Kix writes it into the Activation record and the
      # package index, and every later deploy looks the cluster's state up
      # by it, so it must stay the same for the life of the cluster.
      # `mkFlake` supplies the cluster's `clusters` key when the definition
      # sets none.
      name ? fail {
        message = "kix.buildCluster needs a name. Kix stores it in the cluster's deploy records, so it must stay the same for the life of the cluster.";
        fix = "Set name = \"...\"; or list the cluster in kix.lib.mkFlake, which names it after its key.";
        clusterOption = "name";
      },
      # Set by `mkFlake` when it supplies `name` from the cluster's
      # `clusters` key. The index records it so that `kix deploy` and
      # `kix plan` can refuse to deploy a cluster that Kix 0.6 named
      # `cluster` under its new name.
      _nameFromFlakeKey ? false,
      modules,
      specialArgs ? { },
      # The cluster's pin file from `kix.pins`. `buildCluster` applies its
      # `instances` map directly. Cluster code reads its `images` map via
      # `pins.get`, and `imageSources` matches values back to those pins.
      pins ? null,
    }:
    let
      # Module evaluation stays lazy so `ref` thunks in config values are not
      # forced here.
      evaluated = lib.evalModules {
        modules = [ (import ../modules.nix) ] ++ modules;
        specialArgs = {
          inherit ref;
          # A module shared by clusters on different Kix versions reads
          # `kix.version` to choose what it writes.
          kix =
            let
              own = {
                inherit mkImport;
                inherit (consumersMod) interface;
              };
            in
            surface.select {
              audience = "modules";
              values = kixlib // own;
              inherit own;
            };
        }
        // specialArgs;
      };

      cfg = evaluated.config;

      # Split `instances` into the instances the cluster declares and the
      # blocks that set no `package`, which only approve controls for an
      # instance Kix adds automatically.
      instancesSplit = clusterChecks.approveOnly.split cfg.instances;
      declaredInstances = instancesSplit.declared;

      # Read each package's metadata once. `peekedMetas` below reuses these
      # for the instances the cluster declares and the ones Kix adds from
      # `availablePackages`.
      declaredMetas = peekMetas declaredInstances;
      availableMetas = peekAvailableMetas normalizedAvail;
      normalizedAvail = normalizeAvailablePackages cfg.availablePackages;

      autoResult = computeAutoInstances {
        explicitInstances = declaredInstances;
        availablePackages = cfg.availablePackages;
        autoNamespace = cfg.autoNamespace;
        peekedMetas = declaredMetas;
        inherit availableMetas;
      };

      mergedInstances = clusterChecks.approveOnly.merge {
        inherit (autoResult) autoInstances;
        declared = declaredInstances;
        inherit (instancesSplit) approveOnly;
      };

      # Build `ref.<ns>.<inst>` pointers for every name auto-instantiation could
      # produce. Because this set is known before auto-instantiation runs,
      # `computeAutoInstances` and the phase-1 pre-pass can read `deps.x = ref.a.b`
      # without recursion. Wired dependencies then receive config injections and
      # `meta.scope` and version checks just like auto-resolved dependencies.
      # `resolveArg` dereferences each pointer, while `_refTargetsCheck` rejects
      # pointers to candidate instances that were never created.
      ref =
        lib.mapAttrs
          (
            nsName: instNames:
            lib.genAttrs instNames (instName: {
              _type = "kix-ref";
              namespace = nsName;
              instanceName = instName;
            })
          )
          (possibleInstanceNames {
            explicitInstances = declaredInstances;
            availablePackages = cfg.availablePackages;
            autoNamespace = cfg.autoNamespace;
          });

      _refTargetsCheck = checkRefTargets {
        instances = declaredInstances;
        inherit mergedInstances;
      };

      # Validate `extraDeps` on inactive instances too so misplaced or malformed
      # entries fail before anything activates the instance.
      _extraDepsCheck = checkExtraDeps {
        instances = declaredInstances;
        inherit mergedInstances;
      };

      _instancePinsCheck = clusterChecks.instancePins {
        clusterName = name;
        inherit pins mergedInstances;
        inherit (instancePinsLib) relativeFile;
      };

      # Return the `instances` pin entry for `<nsName>/<instName>`, or null.
      instancePinsOf =
        nsName: instName:
        let
          key = instKey nsName instName;
        in
        if pins != null && pins.instances ? ${key} then
          {
            file = if pins.file == null then "the pins attrset" else pins.file;
            options = pins.instances.${key};
          }
        else
          null;

      allNsNames = lib.unique (builtins.attrNames cfg.namespaces ++ builtins.attrNames mergedInstances);

      isSentinelNs = nsName: lib.hasPrefix "_" nsName;
      realNsNames = builtins.filter (n: !isSentinelNs n) allNsNames;

      # When this cluster loads a platform interface, stamp every rendered
      # namespace with the interface's consumer label, Pod Security level, and
      # quota.
      consumerSide = consumersMod.consumer { inherit name cfg self; };
      namespaceConfig =
        nsName:
        let
          own = cfg.namespaces.${nsName} or { };
        in
        if consumerSide == null then own else consumerSide.stamp nsName own;

      # The namespace levels must not read the evaluated instances, because
      # every instance references its Namespace, which carries the level.
      podSecurityCheck = clusterChecks.podSecurity {
        floor = cfg.cluster.podSecurity;
        platformNamespaces = cfg.networkPolicy.platformNamespaces or [ ];
        clusterNamespaces = cfg.namespaces;
        inherit
          namespaceConfig
          consumerSide
          allNsNames
          deployedNsNames
          mergedInstances
          resolvableInstances
          peekedMetas
          allInstancesList
          collectResources
          ;
      };

      nsResources = builtins.listToAttrs (
        map (nsName: {
          name = nsName;
          value = mkNamespace (
            {
              name = nsName;
            }
            // namespaceConfig nsName
            // {
              podSecurity = podSecurityCheck.namespaceLevel nsName;
            }
          );
        }) allNsNames
      );

      # The package metadata of every instance, for the resolution indexes
      # and instanceInfo. A declared instance wins over one Kix adds, as in
      # `mergedInstances`, and an added instance is named after its
      # `availablePackages` entry.
      peekedMetas = lib.mapAttrs (
        nsName: nsInsts:
        lib.mapAttrs (
          instName: _: declaredMetas.${nsName}.${instName} or availableMetas.${instName}
        ) nsInsts
      ) mergedInstances;

      # Resolve dependencies, roles, and annotation domains against active
      # instances only. An inactive optional instance emits nothing, and an
      # inactive optional import emits no marker, so the deploy would never
      # check the resource a consumer read from it. Only a demand in
      # computeAutoInstances activates an optional instance or import, and
      # isActive reads that result, not these resolutions.
      resolvableInstances = onlyActive mergedInstances;

      # Build each resolvable instance's binding facts (name, aliases, scope,
      # whether it is an import, and why it was activated) without forcing the
      # instance fixpoint. `buildResolutionIndex` reads them.
      staticMeta = lib.mapAttrs (
        nsName: nsInsts:
        lib.mapAttrs (
          instName: instCfg:
          let
            packageMeta = peekedMetas.${nsName}.${instName};
          in
          {
            _meta = {
              instanceName = instName;
              namespaceName = nsName;
              namespace = nsName;
              aliases = meta.effectiveAliases {
                instanceAliases = instCfg.aliases or null;
                inherit packageMeta;
              };
              defaultAliases = packageMeta.defaultAliases or [ ];
              isImport = isImportAt nsName instName;
              scope = meta.scopeOf packageMeta;
              servesCluster = meta.servesCluster packageMeta;
              autoInstantiatedFor = instCfg._autoInstantiatedFor or null;
              # A dependency demand created this instance from
              # availablePackages or switched on this optional instance. The
              # cluster author chose where it lives, so it binds from any
              # namespace.
              demanded =
                (instCfg._autoInstantiatedFor or null) != null
                || ((instCfg.optional or false) && autoResult.activatedOptionals ? ${instKey nsName instName});
            };
          }
        ) nsInsts
      ) resolvableInstances;

      resolutionIndex = buildResolutionIndex staticMeta;

      # Validate role declarations for every configured instance, including
      # inactive optionals. Role lookup uses the filtered rolesIndex below.
      rolesIndexAll = roles.buildRolesIndex {
        instances = mergedInstances;
        inherit peekedMetas;
      };
      _rolesValidation = builtins.deepSeq rolesIndexAll null;

      rolesIndex = onlyActive rolesIndexAll;

      # Map annotation domains to declarers. `checks` forces the index, so
      # duplicate or malformed declarations fail even when the scorecard is
      # disabled.
      annotationDomainIndex = roles.buildAnnotationDomainIndex {
        instances = resolvableInstances;
        inherit peekedMetas;
      };

      # `cluster.factBehavior` overrides CRD declarations. `checks` validates
      # every entry.
      factBehaviorOverrides = cfg.cluster.factBehavior or { };

      # Keep provider outputs lazy because they read the clusterInstances
      # fixpoint. Check each output contract when a consumer first accesses
      # the role. Memoize one provider lookup per role because many consumers
      # can request the same provider.
      roleProviders = lib.genAttrs roles.roleNames (
        role:
        let
          lookup = roles.findRoleProvider {
            inherit role rolesIndex;
            clusterRoles = cfg.cluster.roles;
          };
        in
        if lookup == null then
          null
        else
          lookup
          // {
            # The resource a consumer orders after: the provider's main
            # resource, or an import's marker.
            root = clusterInstances.${lookup.ns}.${lookup.inst}._deployRoot;
            # The provider's metadata, which reading does not evaluate the
            # instance (`core/dns-peers.nix` reads `dnsPeers` from it, and
            # `scope/validators.nix` reads `loadBalancerClass`).
            meta = peekedMetas.${lookup.ns}.${lookup.inst};
            out = roles.checkOutContract {
              inherit role;
              providerLabel = instKey lookup.ns lookup.inst;
              out = clusterInstances.${lookup.ns}.${lookup.inst}.out or null;
            };
          }
      );

      findRoleProvider =
        role: builtins.seq (roles.assertKnownRole "findRoleProvider" role) roleProviders.${role};

      # Reject exclusive-binding conflicts and duplicate strong providers even
      # when no consumer requests the role.
      _roleBindingsCheck = roles.checkRoleBindings {
        clusterRoles = cfg.cluster.roles;
        inherit rolesIndex;
      };

      # The cluster's DNS: the active provider of the `dns` role, or null.
      # Workloads that reach a Service order after its `root`.
      dnsProvider = findRoleProvider "dns";

      # Report missing DNS when no instance claims the `dns` role. An
      # inactive claimant, such as a flavour's platform-dns import, declares
      # DNS that workloads do not order on.
      dnsMissing =
        dnsProvider == null
        &&
          roles.roleCandidates {
            role = "dns";
            rolesIndex = rolesIndexAll;
          } == [ ];

      # Where pods send DNS queries, from the `meta.dnsPeers` of the `dns`
      # role's active provider. Without one, an import that claims the role
      # still describes the platform's DNS, so its peers apply although it
      # is optional and nothing activated it (a flavour's `platform-dns`).
      # Workloads do not order on an inactive import, and the peers order
      # nothing.
      dnsPeerSource =
        let
          active = dnsProvider;
          inactiveImports = builtins.filter (c: c.isImport) (
            roles.roleCandidates {
              role = "dns";
              rolesIndex = rolesIndexAll;
            }
          );
          withMeta = c: c // { meta = peekedMetas.${c.ns}.${c.inst}; };
        in
        if active != null then
          active
        else if builtins.length inactiveImports == 1 then
          withMeta (builtins.head inactiveImports)
        else
          null;

      clusterCtx = {
        config = cfg;
        dnsPeers = dnsPeersLib.dnsPeersOf dnsPeerSource;
        inherit
          scorecardEnabled
          findRoleProvider
          dnsProvider
          realNsNames
          deployedNsNames
          ;
      };

      workloadInterceptors = hooks.collectHooks cfg "workloadInterceptors";
      instanceProcessors = hooks.collectHooks cfg "instanceProcessors";
      clusterProcessors = hooks.collectHooks cfg "clusterProcessors";

      # The availability and package `kix` of each managed instance. They
      # read only peeked metadata and the cluster config, so phase 1 and the
      # instance call the package with the same values.
      instanceInputs = lib.mapAttrs (
        nsName:
        lib.mapAttrs (
          instName: instCfg:
          packageInputs {
            instanceName = instName;
            namespaceName = nsName;
            inherit instCfg;
            clusterConfig = cfg;
            peekedPackageMeta = peekedMetas.${nsName}.${instName};
          }
        )
      ) mergedInstances;

      # Call each package with a placeholder scope, find the dependencies
      # its `build` takes, and resolve each once. `resolutions` holds the
      # `resolveArg` records, which the config injections and the instance
      # read. A `ref` binds through the index, and any other explicit `deps`
      # value binds directly and receives no config injections. Resolution is
      # lazy, and only an active instance's records are read: an inactive
      # optional instance deploys nothing, so it injects no config.
      phase1Instances = lib.mapAttrs (
        nsName: nsInsts:
        lib.mapAttrs (
          instName: instCfg:
          if isImportAt nsName instName then
            {
              active = isActive nsName instName;
              discoveredDeps = { };
              depsEnrichment = { };
              resolutions = { };
              packageOptions = { };
              packageConfig = { };
            }
          else
            let
              inputs = instanceInputs.${nsName}.${instName};
              raw = callPackagePhase1 {
                package = instCfg.package;
                scope = {
                  instanceName = instName;
                  namespaceName = nsName;
                };
                availability = inputs.availability.level;
                inherit (inputs) kix;
                instance = instKey nsName instName;
              };
              discoveredDeps = discoverBuildDeps raw.build;
              depsEnrichment = raw.deps or { };
            in
            {
              active = isActive nsName instName;
              inherit discoveredDeps depsEnrichment;
              resolutions = resolveDeps {
                declaredDeps = discoveredDeps;
                inherit resolutionIndex depsEnrichment;
                namespace = nsName;
                requester = instKey nsName instName;
                addedFor = instCfg._autoInstantiatedFor or [ ];
                requesterName = instName;
                explicitOverrides = instCfg.deps or { };
              };
              packageOptions = raw.options or { };
              packageConfig = raw.config or { };
            }
        ) nsInsts
      ) mergedInstances;

      _depsKeysCheck = checkDepsKeys { inherit mergedInstances phase1Instances; };

      configInjections = buildConfigInjections phase1Instances;

      resolveInjectionsAgainst =
        configMap: nsName: instName:
        map (
          inj:
          if builtins.isFunction inj.config then
            let
              consumerCfg = configMap.${inj.consumerNs}.${inj.consumerInst} or { };
            in
            inj // { config = inj.config consumerCfg; }
          else
            inj
        ) (configInjections.${nsName}.${instName} or [ ]);

      configsOf = lib.mapAttrs (_: lib.mapAttrs (_: e: e.config));

      # Return the arguments of `evaluateInstanceModules` for one instance,
      # without its instance pins. `evaluations` holds every instance's own
      # evaluation, for the config that other instances inject.
      instanceModuleArgs = evaluations: nsName: instName: {
        inherit (phase1Instances.${nsName}.${instName}) packageOptions packageConfig;
        packageConfigFile = "package config of ${nsName}/${instName}";
        namespaceName = nsName;
        instanceName = instName;
        instCfg = mergedInstances.${nsName}.${instName};
        clusterConfig = cfg;
        configInjections = resolveInjectionsAgainst (configsOf evaluations) nsName instName;
      };

      # Evaluate every instance's config once, in a config-only fixpoint, so
      # that consumer-to-dependency config injections do not depend on full
      # instance views. The instance reads its config from here, and
      # `imageSources` reads the options.
      instanceEvaluations = lib.fix (
        selfEval:
        lib.mapAttrs (
          nsName: nsInsts:
          lib.mapAttrs (
            instName: _:
            if isImportAt nsName instName then
              {
                config = { };
                options = { };
              }
            else
              evaluateInstanceModules (
                instanceModuleArgs selfEval nsName instName
                // {
                  instancePins = instancePinsOf nsName instName;
                }
              )
          ) nsInsts
        ) mergedInstances
      );

      # Evaluate full instance views after every injected config is an attrset.
      clusterInstances = lib.fix (
        self:
        lib.mapAttrs (
          nsName: nsInsts:
          lib.mapAttrs (
            instName: instCfg:
            evaluateInstance {
              instanceName = instName;
              namespaceName = nsName;
              inherit instCfg nsResources;
              namespaceResource = nsResources.${nsName};
              # A sentinel key names no real namespace, so its record goes to
              # `cluster.recordNamespace`. Referencing that Namespace when the
              # cluster manages it orders the record after it.
              recordNamespace =
                if isSentinelNs nsName then
                  nsResources.${cfg.cluster.recordNamespace} or cfg.cluster.recordNamespace
                else
                  nsResources.${nsName};
              allInstances = self;
              clusterLabels = cfg.clusterLabels;
              clusterConfig = cfg;
              inherit resolutionIndex;
              globalPartsOverlays = cfg.globalPartsOverlays;
              inherit workloadInterceptors instanceProcessors clusterCtx;
              inherit annotationDomainIndex factBehaviorOverrides scorecardRules;
              peekedPackageMeta = peekedMetas.${nsName}.${instName};
              inputs = instanceInputs.${nsName}.${instName};
              phase1 = phase1Instances.${nsName}.${instName};
              evaluatedConfig = instanceEvaluations.${nsName}.${instName}.config;
              isInstanceActive = isActive;
            }
          ) nsInsts
        ) mergedInstances
      );

      isActive =
        nsName: instName:
        let
          instCfg = mergedInstances.${nsName}.${instName};
          isOptional = instCfg.optional or false;
        in
        !isOptional || autoResult.activatedOptionals ? ${instKey nsName instName};

      # Return a set keyed by namespace and instance name with only the
      # entries of active instances.
      onlyActive = lib.mapAttrs (
        nsName: nsInsts: lib.filterAttrs (instName: _: isActive nsName instName) nsInsts
      );

      # Return whether an instance is an import (`kix.mkImport`).
      isImportAt = nsName: instName: packageLib.isImport mergedInstances.${nsName}.${instName}.package;

      activeClusterInstances = onlyActive clusterInstances;

      allInstancesList = builtins.concatMap builtins.attrValues (
        builtins.attrValues activeClusterInstances
      );

      collectResources =
        inst:
        helpers.instancePartResources inst
        ++ (if inst ? _packageInstance then [ inst._packageInstance ] else [ ])
        ++ (inst._hookResources or [ ]);

      # Instance keys that hold each store path, sorted, keyed by path.
      holdersOf = builtins.mapAttrs (_: keys: builtins.sort builtins.lessThan (lib.unique keys)) (
        builtins.zipAttrsWith (_: keys: keys) (
          map (
            inst:
            builtins.listToAttrs (
              map (r: {
                name = outPathKey r;
                value = instKeyOf inst;
              }) (collectResources inst)
            )
          ) allInstancesList
        )
      );

      # Return the resources the package index and the owner map list under
      # an instance, so that every store path is listed under exactly one
      # instance. A resource that several instances hold, such as an import
      # marker a provider exposes through `out`, belongs to the instance whose
      # scope built it when that instance is active and holds it. Otherwise it
      # belongs to the first holder by instance key, which keeps its
      # `kix.run/package` stable across unrelated hash changes.
      ownedResources =
        inst:
        builtins.filter (
          r:
          let
            holders = holdersOf.${outPathKey r} or [ ];
            builder = r._build.builtBy or null;
            owner = if builder != null && builtins.elem builder holders then builder else builtins.head holders;
          in
          holders == [ ] || owner == instKeyOf inst
        ) (collectResources inst);

      # Namespaces that hold at least one active instance Kix deploys. An
      # import (`kix.mkImport`) and an inactive optional instance deploy
      # nothing, so they do not count. An import evaluates through the
      # import scope, which marks the endpoint facts it mints as `imported`
      # (`core/resource.nix`, `eval/import.nix`): the same test, seen from a
      # dependency edge.
      deployedNsNames = builtins.filter (
        nsName:
        builtins.any (instName: isActive nsName instName && !(isImportAt nsName instName)) (
          builtins.attrNames (mergedInstances.${nsName} or { })
        )
      ) realNsNames;

      # `resources` holds the sealed resources of every active instance,
      # including the policies instance hooks derived.
      clusterHookCtx = {
        cluster = clusterCtx;
        inherit nsResources realNsNames;
        resources = builtins.concatMap collectResources allInstancesList;
        # The `out` of every active instance Kix deploys. An import is left
        # out, because the cluster it stands for writes its objects.
        instances =
          map
            (inst: {
              inherit (inst._meta) namespaceName instanceName;
              inherit (inst) out;
            })
            (
              builtins.filter (
                inst: !(isImportAt inst._meta.namespaceName inst._meta.instanceName)
              ) allInstancesList
            );
        # The ingress each Service granted to a consumer cluster needs.
        consumerIngressGrants = if platformSide == null then [ ] else platformSide.ingressGrants;
        # A cluster processor builds outside any package, with the core
        # constructor. Its `ctx.emit.mkResource` writes `kix.run/derived-by`
        # with the hook's name, as an instance hook's emitter does.
        emitFor = name: {
          mkResource =
            args:
            k8s.mkResource (
              args
              // {
                annotations = (args.annotations or { }) // {
                  ${kixKeys.derivedBy} = name;
                };
              }
            );
        };
      };
      clusterHookResults = map (p: p clusterHookCtx) clusterProcessors;
      # Preserve hook execution order (priority, then name) in both Activation
      # dependencies and the manifest list because order affects output hashes.
      clusterHookResources = builtins.concatMap (r: r.resources or [ ]) clusterHookResults;
      clusterHookChecks = builtins.concatMap (r: r.checks or [ ]) clusterHookResults;
      clusterHookWarnings = builtins.concatMap (r: r.warnings or [ ]) clusterHookResults;

      scorecardConfig = cfg.scorecard or { };
      # Whether the scorecard's policy rules run. `eval/instance.nix` reads
      # it from `clusterCtx`.
      scorecardEnabled = scorecard.enabled scorecardConfig;
      scorecardRules = scorecard.rulesBySubject (scorecardConfig.rules or { });

      instanceScorecardFindings =
        if scorecardEnabled then
          builtins.concatMap (inst: inst._scorecardFindings or [ ]) allInstancesList
        else
          [ ];

      # The netpol plugin gives the enforcer's policy kinds, so the namespace
      # rules stay free of any enforcer's vocabulary.
      networkPolicyKinds = cfg.networkPolicyEnforcer.policyKindsFor clusterCtx;

      namespaceScorecardFindings =
        if scorecardEnabled then
          builtins.concatMap (
            nsName:
            let
              activeNsInstances = activeClusterInstances.${nsName} or { };
              nsResources = builtins.concatMap (inst: map (r: r.rawManifest or { }) (collectResources inst)) (
                builtins.attrValues activeNsInstances
              );
            in
            scorecard.evaluateNamespaceRules {
              rules = scorecardRules;
              instances = activeNsInstances;
              resources = nsResources;
              namespaceName = nsName;
              inherit networkPolicyKinds;
              settings = scorecardConfig;
            }
          ) realNsNames
        else
          [ ];

      clusterScorecardFindings =
        if scorecardEnabled then
          scorecard.evaluateClusterRules {
            rules = scorecardRules;
            externalNames = externalRefNames;
            # Cluster rules see active instances in real namespaces. Inactive
            # optionals and sentinel namespaces do not make a namespace managed.
            allInstances = lib.filterAttrs (_: insts: insts != { }) (
              lib.filterAttrs (nsName: _: builtins.elem nsName realNsNames) activeClusterInstances
            );
            allResources = builtins.concatMap (
              inst: map (r: r.rawManifest or { }) (collectResources inst)
            ) allInstancesList;
            derivedResources = map (r: r.rawManifest or { }) clusterHookResources;
            clusterConfig = cfg;
            settings = scorecardConfig;
          }
        else
          [ ];

      # The accepting entries of `scorecard.exceptions` that accepted
      # nothing. No instance or namespace owns one.
      unusedExceptionFindings =
        if scorecardEnabled then
          scorecard.unusedExceptions {
            settings = scorecardConfig;
            findings =
              instanceScorecardFindings
              ++ namespaceScorecardFindings
              ++ clusterScorecardFindings
              ++ resolvedWarnings.findings;
            usedByWarnings = resolvedWarnings.usedExceptions;
          }
        else
          [ ];

      allScorecardFindings =
        instanceScorecardFindings
        ++ namespaceScorecardFindings
        ++ clusterScorecardFindings
        ++ resolvedWarnings.findings
        ++ unusedExceptionFindings;

      extraImages =
        let
          perInstance = builtins.concatMap (
            inst:
            let
              imgs = inst.out.extraImages or [ ];
              instName = inst._meta.instanceName or "<unknown>";
              nsName = inst._meta.namespaceName or "<unknown>";
            in
            map (img: {
              image = img;
              source = {
                kind = "PackageInstance";
                namespace = nsName;
                name = instName;
                container = "<operator-managed>";
              };
            }) imgs
          ) allInstancesList;
        in
        if perInstance == [ ] then null else perInstance;

      # Record the origin of each image option value for `kix-image-sources.json`.
      # Keep this metadata outside the Activation resource so moving an image
      # value between Nix code and a pin file does not change the Activation
      # hash.
      #
      # This reads the instances' evaluated options and nothing they render, so
      # it is also available for a cluster that a check refuses.
      imageSources =
        let
          pinsFile = if pins == null then null else instancePinsLib.pathInFlake self pins.file;
        in
        {
          version = 1;
          cluster = name;
          inherit pinsFile;
          # Record why `pinsFile` is null when a pin file was provided: either
          # `self` was not passed (`flake_unknown`) or the file lives outside
          # `self` (`outside_flake`).
          pinsFileUnknown =
            if pins == null || pins.file == null || pinsFile != null then
              null
            else if self == null then
              "flake_unknown"
            else
              "outside_flake";
          images = lib.concatLists (
            lib.concatLists (
              lib.mapAttrsToList (
                nsName:
                lib.mapAttrsToList (
                  instName: _:
                  let
                    instancePins = instancePinsOf nsName instName;
                  in
                  lib.optionals (!(isImportAt nsName instName)) (
                    instancePinsLib.imageSources {
                      namespaceName = nsName;
                      instanceName = instName;
                      evaluation = instanceEvaluations.${nsName}.${instName};
                      packageConfigFile = "package config of ${nsName}/${instName}";
                      withoutPins =
                        if instancePins == null then
                          null
                        else
                          evaluateInstanceModules (instanceModuleArgs instanceEvaluations nsName instName);
                      inherit instancePins pins self;
                    }
                  )
                )
              ) (onlyActive mergedInstances)
            )
          );
        };

      scorecardReport =
        if scorecardEnabled then
          scorecard.buildScorecardReport {
            findings = allScorecardFindings;
            rules = scorecard.rulesRun scorecardConfig;
            rulesOff = scorecard.rulesOff scorecardConfig;
          }
        else
          null;

      platformSide =
        if cfg.consumers == { } then
          null
        else
          consumersMod.platform {
            inherit
              name
              cfg
              realNsNames
              mergedInstances
              clusterInstances
              peekedMetas
              isActive
              ;
          };

      platformResources = if platformSide == null then [ ] else platformSide.resources;

      # `collectResources` can encounter aliases of the same resource. Collapse
      # equal store paths before checking identity collisions and writing the
      # manifest list.
      allResources = dedupeByPath (resourcesBeforeRecord ++ [ activation ]);

      # Collect every resource except the Activation record, which references
      # the package index built from these resources.
      resourcesBeforeRecord =
        (builtins.concatMap collectResources allInstancesList)
        ++ (builtins.concatMap namespaceResources realNsNames)
        ++ clusterHookResources
        ++ platformResources;

      # Return the Namespace of `nsName` and the objects the cluster sets on it.
      namespaceResources =
        nsName:
        let
          ns = nsResources.${nsName};
        in
        [ ns.resource ]
        ++ (if ns.quota != null then [ ns.quota ] else [ ])
        ++ (if ns.limits != null then [ ns.limits ] else [ ])
        ++ builtins.attrValues ns.netpols;

      # The objects of each namespace that `namespaces.<name>` names and no
      # active instance is in. An active instance refers to its own namespace.
      # The namespaces of inactive optional instances stay out of the build.
      emptyNamespaceResources = builtins.concatMap namespaceResources (
        builtins.filter (n: !isSentinelNs n && (activeClusterInstances.${n} or { }) == { }) (
          builtins.attrNames cfg.namespaces
        )
      );

      # Remove Nix string context from the manifest list consumed by the CLI,
      # manifest writer, and cross-resource validation.
      rawManifestList = map (
        r: builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.toJSON r.rawManifest))
      ) allResources;

      activation = k8s.mkActivation (
        {
          inherit name;
          instances = lib.mapAttrs (
            _nsName: nsInsts: lib.mapAttrs (_: inst: inst._packageInstance.out.name) nsInsts
          ) activeClusterInstances;
          index = packageIndex;
          # The build is what the record reaches, and no instance refers to an
          # empty namespace.
          extraDeps = emptyNamespaceResources ++ clusterHookResources ++ platformResources;
          kubernetesUid = cfg.cluster.kubernetes.uid;
        }
        // lib.optionalAttrs (platformSide != null) {
          consumers = platformSide.recordConsumers;
          inherit (platformSide) interfaceFiles;
        }
        // lib.optionalAttrs (consumerSide != null) {
          interfaces = consumerSide.recordInterfaces;
        }
      );

      # Preserve string context on every path in the index so the Activation
      # record retains store references to all resources, including import
      # markers that no other object references. Map keys can drop string
      # context because each instance's value list already includes its own
      # PackageInstance marker.
      packageIndex = builtins.toFile "kix-packages.json" (builtins.toJSON packageIndexContent);

      # List the store paths the CLI reads for this build. Each path keeps its
      # string context, so the index references every file it names and its
      # closure holds the whole build. Every listed file is a `builtins.toFile`
      # path, so evaluating the index builds nothing. Kix records this file's
      # store path as `kix.run/built-via`.
      activationIndex = builtins.toFile "kix-activation-${name}.json" (
        builtins.toJSON ({ version = 1; } // activationFiles)
      );

      # The store paths of the build's files, keyed as the activation index
      # names them. `mkFlake` links the same files into the
      # `cluster-<name>-activation` output of a project that uses the nix
      # builder.
      activationFiles =
        let
          jsonFile = fileName: value: builtins.toFile fileName (builtins.toJSON value);
        in
        {
          activation = "${activation}";
          packages = packageIndex;
          scorecard = if scorecardReport == null then null else jsonFile "kix-scorecard.json" scorecardReport;
          extraImages = if extraImages == null then null else jsonFile "kix-extra-images.json" extraImages;
          imageSources = jsonFile "kix-image-sources.json" imageSources;
          interfaces = if platformSide == null then { } else platformSide.interfaces;
          warnings = jsonFile "kix-warnings.json" libraryWarnings;
        };

      # The library's warnings that the build lists, as records
      # (`core/error.nix`). The CLI reads them from `kix-warnings.json`,
      # because it shows Nix's trace output only when an evaluation fails.
      # The scorecard report carries the scorecard's own warnings, and the
      # library warnings that the cluster's settings lowered to `info` or
      # accepted.
      libraryWarnings = resolvedWarnings.warnings;

      # Every warning the library raised, before the cluster's settings.
      raisedWarnings =
        clusterDiagnostics.warnings
        ++ map clusterWarning (
          availabilityChecks.clusterWarnings cfg.cluster
          ++ map (named "library.hookWarning") clusterHookWarnings
          ++ dnsWarnings
          ++ lib.optionals (platformSide != null) platformSide.warnings
          ++ lib.optionals (consumerSide != null) consumerSide.warnings
          ++ kubernetesVersionCheck.warnings
          ++ validate.rbacWarnings crossResourceInputs
        );

      # Return a warning about the whole cluster as a record.
      clusterWarning = warningFor {
        instance = null;
        ruleProblem = registry.ruleProblem { };
      };

      # The warning names the packages of the cluster's instances declare
      # (`meta.warnings`), which the scorecard settings may use.
      declaredWarnings = packageWarnings.collect (
        lib.concatLists (
          lib.mapAttrsToList (
            nsName: metas:
            lib.mapAttrsToList (instName: meta: {
              instance = instKey nsName instName;
              inherit meta;
            }) metas
          ) peekedMetas
        )
      );

      # The library's warnings at the levels `scorecard.levels` and
      # `scorecard.exceptions` give them, with the level a package declares
      # as a declared warning's built-in level. These settings apply with
      # the scorecard on or off. With it off there is no scorecard report,
      # so a warning at `info` or an accepted one is listed nowhere.
      resolvedWarnings = scorecard.resolveWarnings {
        settings = scorecardConfig;
        warnings = raisedWarnings;
        packageWarnings = declaredWarnings.names;
        ownerOf =
          instance:
          let
            inherit (parseInstKey instance) ns inst;
          in
          (peekedMetas.${ns}.${inst} or { }).owner or null;
      };

      kubernetesVersionCheck = clusterChecks.kubernetesVersion {
        clusterName = name;
        inherit (cfg) k8sVersion;
      };

      # Report missing DNS once for the cluster, however many instances
      # lack it.
      dnsWarnings =
        lib.optional (dnsMissing && builtins.any (inst: !(inst._isImport or false)) allInstancesList)
          {
            rule = "library.noDnsInstance";
            message = "cluster '${name}' has no DNS instance, so Kix will not wait for DNS to be ready before deploying workloads.";
            fix = "If the cluster already runs DNS, add a cluster flavor (kix.flavors.<name>) to modules, or import the DNS workload with kix.mkImport (setting kind, apiVersion, roles = [ \"dns\" ], out.name, and out.fqdn). To deploy CoreDNS with Kix, add a packages.experimental.coredns instance.";
          };

      # The platform whose interface file supplied `k8sVersion`, or null when
      # the definition writes it or nothing sets it. `kix.interface` sets the
      # value with `mkDefault` (priority 1000), so a definition's own value
      # outranks it and the option's priority tells the two apart. The CLI's
      # refusal then names the platform and offers a new interface file as
      # the fix.
      k8sVersionFrom =
        let
          supplying = lib.filterAttrs (
            _: i: cfg.k8sVersion != null && (i.facts.k8sVersion or null) == cfg.k8sVersion
          ) cfg.interfaces;
        in
        if evaluated.options.k8sVersion.highestPrio == 1000 && supplying != { } then
          builtins.head (builtins.attrNames supplying)
        else
          null;

      packageIndexContent = {
        cluster = name;
        # The Kubernetes cluster the build is bound to and the version its
        # package checks ran against, read by the CLI before it writes
        # anything. `uid = null` means unbound; `version = null` means
        # `k8sVersion` is unset and the CLI does not compare versions.
        kubernetes = {
          uid = cfg.cluster.kubernetes.uid;
          version = cfg.k8sVersion;
          versionFrom = k8sVersionFrom;
        };
        packages = builtins.listToAttrs (
          map (inst: {
            name = pathKey inst._packageInstance;
            value = map (r: toString r.outPath) (dedupeByPath (ownedResources inst));
          }) allInstancesList
        );
      }
      # `nameFromFlakeKey = true` says that `mkFlake` named the cluster after
      # its `clusters` key because the definition set no `name`. The CLI
      # reads a missing field as `false`. Other builds leave the field out,
      # so their index and Activation record stay as they were.
      // lib.optionalAttrs _nameFromFlakeKey { nameFromFlakeKey = true; }
      # `multiNodeUnset = true` says the definition does not declare
      # `cluster.capabilities.multiNode`, so the build assumes several nodes.
      # `kix deploy` refuses such a build on a cluster with one node. Builds
      # that declare it leave the field out.
      // lib.optionalAttrs (cfg.cluster.capabilities.multiNode == null) { multiNodeUnset = true; };

      # Fail the build on the error findings of namespace and cluster rules
      # here, because no instance owns them. Every finding also reaches the
      # CLI through `scorecardReport`.
      crossScorecardAssertions = scorecard.errorAssertions (
        namespaceScorecardFindings ++ clusterScorecardFindings ++ unusedExceptionFindings
      );

      # Run cross-resource checks on the finished manifest list and convert
      # each failure into a build assertion.
      crossResourceAssertions = map (
        f:
        {
          assertion = false;
        }
        // (if builtins.isString f then { message = f; } else f)
      ) (validate.crossResourceFailures crossResourceInputs);

      crossResourceInputs = {
        manifests = rawManifestList;
        identityHashes = map (r: if r ? outPath then k8s.extractStoreHash r.outPath else null) allResources;
        owners = map (r: resourceOwners.${outPathKey r} or null) allResources;
        externalNames = externalRefNames;
        createdPods = builtins.concatMap (inst: inst._createdPodLabels or [ ]) allInstancesList;
        # Read where each role's rules came from while the manifests still
        # carry string context.
        rbacSources = map (r: validate.rbacSourcesOf r.rawManifest) allResources;
      };

      outPathKey = r: if r ? outPath then pathKey r else "";

      quotaAssertions = clusterChecks.quota {
        inherit realNsNames nsResources namespaceConfig;
        resources = dedupeByPath (builtins.concatMap collectResources allInstancesList);
        isConsumer = consumerSide != null;
        inherit (cfg.cluster) defaultLimits;
        inherit (cfg.cluster.capabilities) fillsContainerRequests;
      };

      # Fail the build on a `scorecard.levels` or `scorecard.exceptions`
      # entry that cannot apply, such as one that names a rule a release
      # removed or that lowers a level without a reason. This holds with the
      # scorecard on or off, so that a cluster that turns it on later has
      # settings that work.
      scorecardSettingAssertions = map (problem: { assertion = false; } // problem) (
        scorecard.settingProblems {
          settings = scorecardConfig;
          packageWarnings = declaredWarnings.names;
        }
        ++ declaredWarnings.problems
      );

      # A library warning that the cluster raised to `error` fails the
      # build with the warning's own text.
      raisedWarningAssertions = map (w: { assertion = false; } // w) resolvedWarnings.errors;

      holdsDataAssertions = clusterChecks.holdsData allInstancesList;

      # Placement checks that read objects of several instances in one
      # namespace, such as an autoscaler beside the workload it scales.
      availabilityAssertions = map (problem: { assertion = false; } // problem) (
        availabilityChecks.clusterChecks {
          resources = builtins.concatMap collectResources allInstancesList;
          ownerOf = r: resourceOwners.${outPathKey r} or null;
          zoneKey = cfg.cluster.topology.zoneKey or null;
          zones = cfg.cluster.capabilities.availabilityZones or null;
        }
      );

      sharedClusterObjectAssertions = clusterChecks.sharedObjects {
        inherit allInstancesList collectResources mergedInstances;
      };

      # Map each resource's store path to the `<ns>/<instance>` that owns it
      # (`ownedResources`). Namespace resources, cluster hook outputs, and the
      # Activation record have no instance owner.
      resourceOwners = builtins.listToAttrs (
        builtins.concatMap (
          inst:
          map (r: {
            name = outPathKey r;
            value = instKeyOf inst;
          }) (ownedResources inst)
        ) allInstancesList
      );

      externalRefNames = clusterChecks.untrackedRefs allResources;

      clusterDiagnostics = meta.collectClusterDiagnostics {
        clusterName = name;
        inherit allInstancesList;
        # A scorecard error names its rule, which may be one of the
        # cluster's own rules.
        ruleNames =
          declaredWarnings.names
          // lib.genAttrs (map (r: r.name) (lib.concatLists (builtins.attrValues scorecardRules))) (_: true);
        extraAssertions =
          crossScorecardAssertions
          ++ map (refusal: { assertion = false; } // refusal) autoResult.besideConsumerRefusals
          ++ kubernetesVersionCheck.assertions
          ++ sharedClusterObjectAssertions
          ++ clusterChecks.claims allInstancesList
          ++ podSecurityCheck.assertions
          ++ quotaAssertions
          ++ scorecardSettingAssertions
          ++ raisedWarningAssertions
          ++ instancePinsLib.unexplainedOlderPins {
            inherit pins;
            inherit (imageSources) images;
          }
          ++ holdsDataAssertions
          ++ availabilityAssertions
          ++ crossResourceAssertions
          ++ (if consumerSide == null then [ ] else consumerSide.assertionsFor rawManifestList);
      };

      instanceInfo = lib.mapAttrs (
        nsName: nsInsts:
        lib.mapAttrs (
          instName: instCfg:
          let
            pkgMeta = peekedMetas.${nsName}.${instName};
          in
          {
            version = pkgMeta.version or null;
            owner = pkgMeta.owner or null;
            package = packageLib.idOf instCfg.package;
            auto = instCfg._autoInstantiated or false;
            # An optional instance that no demand activated is false and
            # deploys nothing.
            active = isActive nsName instName;
            isImport = isImportAt nsName instName;
          }
        ) nsInsts
      ) mergedInstances;

      availablePackagesInfo = lib.mapAttrs (
        name: entry:
        let
          # An inline package given directly lists as "inline". One given as
          # `{ package = ...; }` lists by its `meta`.
          inline = packageLib.isInline cfg.availablePackages.${name};
          pkgMeta = if inline then { } else availableMetas.${name};
        in
        {
          version = if inline then "inline" else pkgMeta.version or null;
          owner = pkgMeta.owner or null;
          package = packageLib.idOf entry.package;
        }
      ) normalizedAvail;

      info = {
        instances = instanceInfo;
        availablePackages = availablePackagesInfo;
      };

      # Packages read `cluster.defaultLimits` only through
      # `kix.options.resources`, so check its type here even when no
      # package declares resources.
      _defaultLimitsCheck = builtins.deepSeq cfg.cluster.defaultLimits null;

      # Every check of the cluster that nothing else reads, forced in this
      # order before the result is returned. Each throws on failure, so the
      # first failing check is the one reported. The failed assertions come
      # last, all together in one error.
      checks = [
        _instancePinsCheck
        _refTargetsCheck
        _depsKeysCheck
        _extraDepsCheck
        _rolesValidation
        _roleBindingsCheck
        _defaultLimitsCheck
        # Duplicate or malformed annotation-domain declarations fail even
        # when the scorecard is off.
        (builtins.deepSeq annotationDomainIndex null)
        (clusterChecks.factBehavior factBehaviorOverrides)
        (hooks.runChecks clusterHookChecks)
        clusterDiagnostics.assertionCheck
      ];
      checked = hooks.runChecks checks;

    in
    # `imageSources` stays readable when a check fails, so that `kix upgrade`
    # and tools that update images can read it before the project builds.
    lib.mapAttrs (_: builtins.seq checked) {
      _type = "k8s-cluster-v2";
      inherit name;

      inherit clusterInstances;
      instances = clusterInstances;

      namespaces = nsResources;

      inherit
        activation
        activationIndex
        activationFiles
        packageIndex
        packageIndexContent
        info
        extraImages
        ;

      interfaces = if platformSide == null then { } else platformSide.interfaces;

      diagnostics = {
        warnings = libraryWarnings;
        inherit (clusterDiagnostics) assertions failedAssertions;
      };

      out = {
        maintenance = {
          enable = cfg.cluster.maintenance.enable or false;
          reason = cfg.cluster.maintenance.reason or null;
          until = cfg.cluster.maintenance.until or null;
        };
      };

      inherit scorecardReport;

      rawManifests = rawManifestList;
    }
    // {
      inherit imageSources;
    };
}
