# Evaluate one instance. `packageInputs` gives what the package receives
# besides its scope, computed before phase 1 so that phase 1 and
# `evaluateInstance` call the package with the same values.
#
# `evaluateInstance` binds the phase-1 `resolutions` to the views of the
# instances they name, reads the instance's config from the cluster's config
# fixpoint, and calls `build` with the real scope. It merges the build entries
# with `mergeCollide` in the parts fixpoint, applies overlays, drains
# `_build.injectedResources`, runs the instance processors, runs the instance
# checks (the core availability checks, a PersistentVolumeClaim only as the
# root), and builds the PackageInstance and the view (`view.nix`). An import
# goes to `eval/import.nix` instead.
#
# A view's `_deployRoot` is the resource a dependent orders after: the
# package's `root` for a managed instance, the marker for an import. Its
# `root` is the PackageInstance.

{
  lib,
  k8s,
  meta,
  helpers,
  kixlib,
  scorecard,
  edgeAnalysis,
  scope,
  view,
  resolve,
  import_,
}:

let
  inherit (import ../core/error.nix { inherit lib; }) fail failFor named;
  mounts = import ../vocab/mounts.nix { inherit lib; };
  approvals = import ./approvals.nix { inherit lib; };
  packageWarnings = import ../core/package-warnings.nix { inherit lib; };
  kixAnnotations = import ../core/annotations.nix;
  kixKeys = kixAnnotations.keys;
  inherit (k8s) mkPackageInstance;
  inherit (helpers)
    collectTypedAttrs
    knownFolders
    instKey
    pathKey
    dedupeByPath
    closure
    ;
  inherit (scope) mkScopeWithEmit;
  inherit (view) mkPackageView;
  inherit (resolve)
    targetsOf
    depValue
    callPackagePhase1
    buildEntriesOf
    callBuild
    ;
  inherit (import_) evaluateImportInstance;
  inherit (import ./dependency-checks.nix { inherit lib; }) checkDependency;
  inherit (import ../core/resource.nix { inherit lib; }) resourcesIn;
  inherit (import ../core/workload-kinds.nix { inherit lib; }) alertRuleKinds servingKinds;
  availabilityLib = import ../core/availability.nix { inherit lib; };
  availabilityChecks = import ./availability.nix { inherit lib; };
  selectorChecks = import ./selectors.nix { inherit lib; };
  editedParts = import ./edited-parts.nix { inherit lib; };
  packageLib = import ../core/package.nix { inherit lib; };
  dnsPeersLib = import ../core/dns-peers.nix { inherit lib; };
in

{
  # Return what Kix passes a managed instance's package besides its scope:
  # the instance's resolved `availability`, the cluster's `defaultLimits`,
  # and the package's `kix`, whose `options.resources` follows
  # `cluster.defaultLimits`, whose availability helpers stop at the
  # package's ceiling, and whose `withMounts` and `withMountsOn` name the
  # instance in their errors. They need only the package's metadata and the
  # cluster config, so the cluster computes them before phase 1, and phase 1
  # and `evaluateInstance` call the package with the same values.
  packageInputs =
    {
      instanceName,
      namespaceName,
      instCfg,
      clusterConfig,
      peekedPackageMeta,
    }:
    let
      where = instKey namespaceName instanceName;

      # Resolve the instance override or cluster default against the package
      # ceiling and substrate capabilities.
      availability = availabilityLib.resolve {
        capabilities = clusterConfig.cluster.capabilities or { };
        clusterDefault = clusterConfig.cluster.availability.default;
        instanceOverride = instCfg.availability or null;
        ceiling = availabilityLib.ceilingOfMeta {
          value = peekedPackageMeta.availability or null;
          inherit where;
        };
        ceilingReason = availabilityLib.ceilingReasonOfMeta (peekedPackageMeta.availability or null);
        replicasPerDomain = instCfg.replicasPerDomain or { };
        surge = instCfg.surge or { };
        inherit where;
      };

      defaultLimits = clusterConfig.cluster.defaultLimits or (import ../core/default-limits.nix).default;

      clusterOptions = import ../vocab/options.nix { inherit lib defaultLimits; };
    in
    {
      inherit availability defaultLimits;
      kix =
        kixlib
        // mounts.mountsWith (failFor {
          instance = where;
          package = packageLib.idOf instCfg.package;
        })
        // {
          options = kixlib.options // {
            inherit (clusterOptions) resources;
          };
          availability =
            kixlib.availability
            // availabilityLib.underCeiling {
              inherit (availability) ceiling;
              inherit where;
            };
        };
    };

  evaluateInstance =
    {
      instanceName,
      namespaceName,
      instCfg,
      namespaceResource,
      # The namespace of this instance's PackageInstance record.
      recordNamespace ? namespaceResource,
      nsResources ? { },
      clusterLabels,
      resolutionIndex,
      allInstances,
      globalPartsOverlays ? [ ],
      clusterConfig ? { },
      workloadInterceptors ? [ ],
      instanceProcessors ? [ ],
      clusterCtx ? { },
      annotationDomainIndex ? { },
      factBehaviorOverrides ? { },
      # The cluster's scorecard rules, as `scorecard.rulesBySubject` returns
      # them. The cluster computes them once for all its instances.
      scorecardRules ? scorecard.rulesBySubject ((clusterConfig.scorecard or { }).rules or { }),
      # Report whether namespace/instance renders. Only an import reads it,
      # when its `out` or `extraDeps` name another instance.
      # `evaluateImportInstance` receives it through `args`.
      isInstanceActive,
      # The package's metadata, read without evaluating the instance. The
      # cluster reads it once for every instance and passes it in.
      peekedPackageMeta ? meta.peekPackageMeta {
        package = instCfg.package;
        inherit kixlib;
      },
      # `packageInputs` of this instance: its availability, the default
      # limits, and the package's `kix`.
      inputs,
      # The instance's phase-1 record. `resolutions` holds the `resolveArg`
      # record of each dependency the package's `build` takes.
      phase1,
      # The instance's config, evaluated once by the cluster's config
      # fixpoint with the same package inputs and injections.
      evaluatedConfig,
    }@args:

    if packageLib.isImport instCfg.package then
      evaluateImportInstance args

    else
      let
        where = instKey namespaceName instanceName;

        inherit (inputs) availability defaultLimits;
        packageKix = inputs.kix;

        # Workloads that reach a Service order after the cluster DNS
        # provider's deploy root. The provider does not order on itself.
        _dnsRoot =
          let
            provider = clusterCtx.dnsProvider or null;
          in
          if provider == null || (provider.ns == namespaceName && provider.inst == instanceName) then
            null
          else
            provider.root;

        _dnsPeers = clusterCtx.dnsPeers or dnsPeersLib.defaultDnsPeers;

        # The netpol plugin finds the enforcer and binds it to the DNS peers.
        # The enforcer's own instance gets null.
        _networkPolicyEnforcer = clusterConfig.networkPolicyEnforcer.outFor clusterCtx {
          inherit namespaceName instanceName;
        };

        _edgeAnalysis = rec {
          serviceRegistry = edgeAnalysis.mkServiceRegistry _depResourcesForEdges;
          serviceRefRegistry = edgeAnalysis.mkServiceRefRegistry _depResourcesForEdges;
          serviceIndex = edgeAnalysis.mkServiceIndex _depResourcesForEdges;
          inherit (edgeAnalysis) isServiceRef;
          dnsRoot = _dnsRoot;
          edgesFor =
            {
              workloadInput,
              networkDeps,
              conservative,
            }:
            edgeAnalysis.analyzeEdges {
              json = builtins.toJSON { inherit workloadInput networkDeps; };
              inherit
                conservative
                serviceRegistry
                serviceRefRegistry
                serviceIndex
                ;
            };
        };

        scopeParts = mkScopeWithEmit {
          inherit
            instanceName
            namespaceName
            namespaceResource
            clusterLabels
            peekedPackageMeta
            workloadInterceptors
            clusterCtx
            availability
            ;
          networkPolicyEnforcer = _networkPolicyEnforcer;
          dnsPeers = _dnsPeers;
          packageId = packageLib.idOf instCfg.package;
          namespaces = nsResources;
          labelStyle = instCfg.labelStyle;
          selectorLabelsOverride = instCfg.selectorLabels;
          workloadSelectors = instCfg.selectors or { };
          inherit (clusterConfig) clusterDomain;
          capabilities = clusterConfig.cluster.capabilities or { };
          inherit factBehaviorOverrides;
          # The outer fixpoint settles this value before the first mkWorkload call forces it.
          edgeAnalysis = _edgeAnalysis;
          inherit programs;
        };
        scope' = scopeParts.scope;

        _depResourcesForEdges = builtins.concatMap (
          depTarget:
          builtins.filter (v: (v._type or "") == "k8s-resource") (
            collectTypedAttrs {
              excludeKeys = [
                "root"
                "meta"
              ];
            } (depTarget.instance.raw or { })
          )
        ) allDepTargets;

        raw = callPackagePhase1 {
          package = instCfg.package;
          scope = scope';
          availability = availability.level;
          kix = packageKix;
          instance = where;
        };

        packageMeta = packageLib.metaFrom raw;

        depsEnrichment = raw.deps or { };
        deps = instCfg.deps or { };

        inherit (phase1) resolutions;

        bound = lib.filterAttrs (_: r: r.found) resolutions;

        resolvedDeps = lib.mapAttrs (
          arg: r:
          checkDependency {
            scope = scope';
            enrichment = depsEnrichment;
          } arg (depValue allInstances r)
        ) bound;

        resolutionWarnings = builtins.concatMap (r: r.warnings or [ ]) (builtins.attrValues resolutions);

        resolvedDepMeta = lib.mapAttrs (argName: resolution: {
          targets = map (t: {
            resolution = t;
            instance = allInstances.${t.namespace}.${t.instanceName};
          }) (targetsOf resolution);
          value = resolvedDeps.${argName};
        }) (lib.filterAttrs (_: r: !(r.direct or false)) bound);

        allDepTargets = builtins.concatMap (depInfo: depInfo.targets) (builtins.attrValues resolvedDepMeta);

        metaResult = meta.checkMetaStatic {
          inherit
            packageMeta
            instanceName
            namespaceName
            clusterConfig
            resolvedDepMeta
            resolutionIndex
            ;
        };

        allOverlays = globalPartsOverlays ++ (instCfg.partsOverlays or [ ]);
        boundOverlays = map (o: o scope') allOverlays;

        rawBuildEntries = buildEntriesOf raw.build;

        callBuildFn =
          self:
          callBuild {
            inherit self clusterConfig lib;
            config = evaluatedConfig;
            scope = scope';
            kix = packageKix;
            deps = resolvedDeps;
            availability = availability.level;
          } resolvedDeps;

        # `built` holds the parts as the package builds them, and `parts` the
        # same parts after the overlays.
        inherit
          (lib.fix (
            settled:
            let
              self = settled.parts;
              # mergeCollide compares key sets only, keeping the fixpoint lazy.
              # partsOverlays use `//` so they can replace existing parts.
              built = builtins.foldl' (
                acc: fn:
                helpers.mergeCollide {
                  inherit (scope') fail;
                  error = helpers.duplicatePartsError;
                } acc (callBuildFn self fn)
              ) { } rawBuildEntries;
            in
            {
              inherit built;
              parts = builtins.foldl' (acc: overlay: acc // (overlay self acc)) built boundOverlays;
            }
          ))
          built
          parts
          ;

        # What the instance's alert rules are applied after: its root, and each
        # Deployment, StatefulSet, and DaemonSet. The walk reads a part after
        # the overlays only where `built` has a workload, because a rule that
        # an overlay built from `base.<part>` needs this list itself.
        programs =
          let
            isWorkload = r: builtins.elem (r.kind or null) servingKinds;
            workloadsIn =
              depth: before: after:
              if before ? _type then
                lib.optional (isWorkload before && isWorkload after) after
              else if builtins.isList before && builtins.isList after then
                builtins.concatLists (lib.zipListsWith (workloadsIn depth) before after)
              else if builtins.isAttrs before && builtins.isAttrs after && depth > 0 then
                builtins.concatMap (n: workloadsIn (depth - 1) before.${n} after.${n}) (
                  builtins.attrNames (builtins.intersectAttrs before after)
                )
              else
                [ ];
          in
          lib.optional (!(builtins.elem rootRes.kind (servingKinds ++ alertRuleKinds))) rootRes
          ++ workloadsIn 4 (removeAttrs built [
            "root"
            "meta"
          ]) parts;

        rawRoot =
          parts.root or (fail {
            instance = instKey namespaceName instanceName;
            message = "package build returned no 'root' attribute. Every package must set 'root' to the primary resource that other instances depend on.";
            fix = "Add `root = self.<part>;` to the attribute set returned by `build` in the package.";
          });

        rootRes =
          if rawRoot ? resource then
            rawRoot.resource
          else if rawRoot ? _type && rawRoot._type == "k8s-resource" then
            rawRoot
          else
            fail {
              instance = instKey namespaceName instanceName;
              message = "package 'root' must be a resource (from scope.mk*) or `{ resource, requires?, postHooks?, out? }`.";
              fix = "Set `root = self.<part>;` or `root = { resource = self.<part>; requires = [ ... ]; };` in the package's `build`.";
            };

        # Return the resources in one of the lists of `root`.
        rootList =
          field:
          resourcesIn {
            inherit (scope') fail;
            list = "`root.${field}`";
          } (if rawRoot ? resource then rawRoot.${field} or [ ] else [ ]);

        # Monitor and rule objects reference nothing else in the instance,
        # so the PackageInstance requires them directly. Matching by kind
        # also covers a part a partsOverlay replaces and a PodMonitor a
        # package builds itself.
        packageRequires =
          let
            declared = rootList "requires";
            declaredPaths = map (r: builtins.unsafeDiscardStringContext (r.outPath or "")) declared;
            monitorKinds = [
              "ServiceMonitor"
              "PodMonitor"
              "Probe"
              "ScrapeConfig"
              "PrometheusRule"
              "VMServiceScrape"
              "VMPodScrape"
              "VMProbe"
              "VMStaticScrape"
              "VMNodeScrape"
              "VMScrapeConfig"
              "VMRule"
            ];
            monitorParts = builtins.filter (
              r: builtins.elem (r.kind or null) monitorKinds && !(builtins.elem (pathKey r) declaredPaths)
            ) _partResourcesFromParts;
          in
          declared ++ monitorParts;

        postHooks = rootList "postHooks";

        packageOut = if rawRoot ? resource then rawRoot.out or { } else { };

        _partResourcesFromParts = builtins.filter (v: (v._type or "") == "k8s-resource") (
          collectTypedAttrs {
            excludeKeys = [
              "root"
              "meta"
            ];
          } parts
        );

        # Collect resources that workload interceptors attached before sealing.
        _scopeInjectedResources = builtins.concatMap (
          r: r._build.injectedResources or [ ]
        ) _partResourcesFromParts;

        # Name a warning of this instance's package.
        packageWhere = {
          instance = where;
          package = packageLib.idOf instCfg.package;
        };
        namePackageWarning = packageWarnings.namer packageWhere packageMeta;

        # Collect the warnings attached to every resource the instance ships
        # (`_warnings`, `core/resource.nix` and `scope/builders.nix`): its
        # parts, the resources workload interceptors inject, and the
        # resources instance processors return. A resource that two parts
        # name gives its warnings once. A warning that the package attached
        # to one of its parts is named as the warnings the package returns
        # are: `rule` is a short name the package declares, and without one
        # the warning takes the name every such warning shares. The library
        # and the workload interceptors have already set a `library.*` name
        # on what they added to a part. A resource that a hook built is not
        # the package's, so a warning on it takes no name the package
        # declares.
        _resourceWarnings = lib.unique (
          builtins.concatMap (r: map namePackageWarning (r._warnings or [ ])) _partResourcesFromParts
          ++ builtins.concatMap (r: map (named packageWarnings.defaultName) (r._warnings or [ ])) (
            _scopeInjectedResources ++ processorResources
          )
        );

        # collectTypedAttrs excludes root, so the root resource must also be
        # assigned to a named part to be included in the manifest set.
        _rootRendersCheck =
          let
            partPaths = map pathKey _partResourcesFromParts;
          in
          if builtins.elem (pathKey rootRes) partPaths then
            null
          else
            fail {
              instance = instKey namespaceName instanceName;
              message = "package 'root' points to ${rootRes.kind or "a resource"} '${rootRes.name or "?"}', which is not one of this package's named parts (for example, it was built inline on 'root' or taken from a dependency). Kix renders only named parts of the package, so a resource built inline on 'root' would be left out of the build.";
              fix =
                "Define the resource as a named part of this package and point 'root' to it:"
                + "\n  main = scope.mkResource { ... };"
                + "\n  root = self.main;";
            };

        # Storage composes in the cluster definition: a claim is an instance
        # of its own, whose package's root is the claim. Any other package
        # takes a `storage` dependency instead of building a claim.
        _rawClaimCheck =
          let
            claims = builtins.filter (
              r: (r.kind or null) == "PersistentVolumeClaim" && pathKey r != pathKey rootRes
            ) _partResourcesFromParts;
          in
          if claims == [ ] then
            null
          else
            fail {
              instance = instKey namespaceName instanceName;
              message = "PersistentVolumeClaim '${
                (builtins.head claims).name or "?"
              }' is built directly by this package. Only a dedicated claim package (whose `root` resource is the PersistentVolumeClaim, such as `packages.persistent-volume-claim`) can build one.";
              fix =
                "Take a `storage` dependency in `build` and mount it with "
                + "`kix.mount.pvc storage { mountPath = ...; }` (disable built-in persistence if importing a Helm chart), "
                + "then provide a `packages.persistent-volume-claim` instance in the cluster definition.";
            };

        allPartResources = builtins.seq _rootRendersCheck (
          builtins.seq _rawClaimCheck (_partResourcesFromParts ++ _scopeInjectedResources)
        );

        localRegistry = builtins.foldl' (
          acc: r:
          acc
          // {
            ${pathKey r} = {
              resource = r;
            };
          }
        ) { } allPartResources;

        getForwardDeps =
          resource:
          let
            ctx = builtins.getContext (builtins.toJSON resource.rawManifest);
            k8sPaths = builtins.filter (p: builtins.hasAttr p localRegistry) (builtins.attrNames ctx);
            manifestDeps = map (p: localRegistry.${p}.resource) k8sPaths;
            requiresDeps = builtins.filter (r: builtins.isAttrs r && (r._type or "") == "k8s-resource") (
              resource.requires or [ ]
            );
            extraDepsDeps = builtins.filter (r: builtins.isAttrs r && (r._type or "") == "k8s-resource") (
              resource.extraDeps or [ ]
            );
          in
          manifestDeps ++ requiresDeps ++ extraDepsDeps;

        forwardRoots = [ rootRes ] ++ packageRequires ++ postHooks;

        # Return `roots` and every resource they reach through `getForwardDeps`.
        closureOf = closure {
          key = pathKey;
          next = getForwardDeps;
        };

        forwardClosure = closureOf forwardRoots;

        forwardPaths = builtins.listToAttrs (
          map (r: {
            name = pathKey r;
            value = true;
          }) forwardClosure
        );

        inverseDeps =
          let
            nonForward = builtins.filter (r: !(builtins.hasAttr (pathKey r) forwardPaths)) allPartResources;

            referencesForward =
              r:
              let
                ctx = builtins.getContext (builtins.toJSON r.rawManifest);
                ctxPaths = builtins.attrNames ctx;
                listedPaths = map (dep: pathKey dep) (
                  builtins.filter (dep: builtins.isAttrs dep && (dep._type or "") == "k8s-resource") (
                    (r.requires or [ ]) ++ (r.extraDeps or [ ])
                  )
                );
              in
              builtins.any (p: builtins.hasAttr p forwardPaths) (ctxPaths ++ listedPaths);
          in
          builtins.filter referencesForward nonForward;

        uniqueInverseDeps = dedupeByPath inverseDeps;

        processorCtx = {
          inherit (scopeParts) emitFor;
          inherit
            instanceName
            namespaceName
            allPartResources
            packageMeta
            availability
            ;
          cluster = clusterCtx;
          # Check only the forward closure because processor output is added to
          # inverseDeps and would cause infinite recursion.
          forwardReachable = r: builtins.hasAttr (pathKey r) forwardPaths;
        };
        processorResults = map (p: p processorCtx) instanceProcessors;
        availabilityResult = availabilityChecks.instanceChecks {
          inherit
            availability
            namespaceName
            instanceName
            allPartResources
            ;
          zoneKey = clusterConfig.cluster.topology.zoneKey or null;
          zones = clusterConfig.cluster.capabilities.availabilityZones or null;
          topology = clusterConfig.cluster.topology;
          inherit (processorCtx) forwardReachable;
        };
        editedGuard = editedParts.guard {
          inherit namespaceName instanceName;
          resources = allPartResources ++ [ rootRes ];
        };
        selectorGuard = selectorChecks.guard {
          inherit namespaceName instanceName;
          entries = instCfg.selectors or { };
          resources = allPartResources;
        };
        processorResources = builtins.concatMap (r: r.resources or [ ]) processorResults;
        processorWarnings = builtins.concatMap (r: r.warnings or [ ]) processorResults;

        # Record each dependency as "namespace/instance" with its evaluated view.
        # resolvedDepMeta covers auto-resolved dependencies, while directly
        # wired dependencies expose their identity through _meta.
        directDepLinks =
          let
            linkOf =
              v:
              let
                m = if builtins.isAttrs v then v._meta or null else null;
              in
              if builtins.isAttrs m && m ? namespaceName && m ? instanceName then
                [
                  {
                    id = instKey m.namespaceName m.instanceName;
                    instance = v;
                  }
                ]
              else
                [ ];
          in
          map (depTarget: {
            id = instKey depTarget.resolution.namespace depTarget.resolution.instanceName;
            instance = depTarget.instance;
          }) allDepTargets
          ++ builtins.concatMap (v: if builtins.isList v then builtins.concatMap linkOf v else linkOf v) (
            builtins.attrValues deps
          );

        # Follow _depLinks transitively so annotation-domain checks recognize
        # declarers reached through another dependency.
        transitiveDepTargets = builtins.sort builtins.lessThan (
          map (link: link.id) (
            closure {
              key = link: link.id;
              next = link: link.instance._depLinks or [ ];
            } directDepLinks
          )
        );

        scorecardConfig = clusterConfig.scorecard or { };
        scorecardEnabled = clusterCtx.scorecardEnabled or false;
        owner = packageMeta.owner or null;

        shippedResources = allPartResources ++ processorResources;

        # Each shipped object with its manifest-rule findings and the
        # `accept` entries of the call that built it.
        scorecardObjects = map (
          r:
          let
            resource = r.rawManifest;
          in
          {
            kind = resource.kind;
            name = resource.metadata.name or null;
            accept = r._build.accept or [ ];
            findings = scorecard.evaluateManifestRules {
              rules = scorecardRules;
              inherit
                resource
                instanceName
                namespaceName
                owner
                ;
              meta = packageMeta;
              settings = scorecardConfig;
              accept = r._build.accept or [ ];
              keepOff = true;
              acceptedSecretSources = clusterConfig.cluster.secrets.accept or null;
              inherit defaultLimits;
              availability = (availabilityChecks.availabilityOf availability r).level;
              replicasPerDomain = r._build.replicasPerDomain or null;
              surge = r._build.surge or null;
              topology = clusterConfig.cluster.topology;
            };
          }
        ) (builtins.filter (r: (r.rawManifest or { }) ? kind) shippedResources);

        # What the instance's pods need: for each workload it ships, the
        # controls read from its pod template and the reasons its builder
        # call gave, and the controls of pods it creates at runtime.
        podNeeds = {
          workloads = builtins.filter (w: w.needs != [ ]) (
            map (r: {
              kind = r.rawManifest.kind;
              name = r.rawManifest.metadata.name or null;
              needs = approvals.needsOf r.rawManifest;
              reasons = r._build.needs or { };
            }) (builtins.filter (r: (r.rawManifest or { }) ? kind) shippedResources)
          );
          createdPods = builtins.foldl' (acc: m: lib.recursiveUpdate acc m.needs) { } createdPodMarkers;
        };

        createdPodMarkers = markersOf "kix-created-pods";
        markersOf =
          type:
          builtins.filter (v: v._type == type) (
            collectTypedAttrs {
              excludeKeys = [
                "root"
                "meta"
              ];
            } parts
          );

        # Entries of a chart's `accept` for objects the chart did not render.
        scorecardAbsentObjects = map (o: o // { findings = [ ]; }) (
          lib.unique (builtins.concatMap (r: r._build.acceptAbsent or [ ]) shippedResources)
        );

        scorecardPackageFindings = scorecard.evaluatePackageRules {
          rules = scorecardRules;
          resources = map (r: r.rawManifest or { }) shippedResources;
          resourceObjects = shippedResources;
          inherit
            parts
            instanceName
            namespaceName
            owner
            annotationDomainIndex
            ;
          config = evaluatedConfig;
          meta = packageMeta;
          resolvedDepTargets = transitiveDepTargets;
          knownAnnotationDomains = scorecardConfig.knownAnnotationDomains or [ ];
          settings = scorecardConfig;
          accept = builtins.concatMap (o: o.accept) scorecardObjects;
          keepOff = true;
        };

        scorecardFindings =
          if scorecardEnabled then
            scorecard.reportUnusedAcceptances {
              objects = scorecardObjects ++ scorecardAbsentObjects;
              packageFindings = scorecardPackageFindings;
              rules = scorecardRules;
              inherit instanceName namespaceName owner;
              settings = scorecardConfig;
              reportEveryUnused = scorecardConfig.reportEveryUnusedAcceptance or false;
            }
          else
            [ ];

        instanceVersion = meta.instanceVersion { inherit instCfg packageOut packageMeta; };

        packageInstance = mkPackageInstance {
          inherit instanceName namespaceName;
          namespace = recordNamespace;
          mainResource = rootRes;
          inherit packageRequires postHooks;
          inverseDeps = inverseDeps ++ processorResources;
          lifecycle = packageMeta.lifecycle or null;
          # A package that deploys no software has no version, and the
          # record then omits it.
          version = instanceVersion;
          package = packageLib.idOf instCfg.package;
          labels = clusterLabels // {
            "app.kubernetes.io/instance" = instanceName;
            "app.kubernetes.io/managed-by" = "kix";
          };
          extraAnnotations =
            lib.optionalAttrs (instCfg._autoInstantiated or false) {
              ${kixKeys.autoInstantiated} = "true";
            }
            // lib.optionalAttrs (instCfg.optional or false) {
              ${kixKeys.optionalActivated} = "true";
            };
        };

        redundantRequiresWarnings = builtins.concatMap (
          resource:
          let
            reqs = resource.requires or [ ];
            ctx = builtins.getContext (builtins.toJSON resource.rawManifest);
          in
          builtins.concatMap (
            req:
            let
              reqPath = pathKey req;
            in
            if builtins.hasAttr reqPath ctx then
              [
                {
                  inherit resource req;
                }
              ]
            else
              [ ]
          ) (builtins.filter (r: builtins.isAttrs r && (r._type or "") == "k8s-resource") reqs)
        ) allPartResources;

        duplicateRequiresWarnings = builtins.concatMap (
          resource:
          let
            reqs = builtins.filter (r: builtins.isAttrs r && (r._type or "") == "k8s-resource") (
              resource.requires or [ ]
            );
            reqPaths = map (r: {
              path = pathKey r;
              req = r;
            }) reqs;
            go =
              {
                seen,
                dupes,
                queue,
              }:
              if queue == [ ] then
                dupes
              else
                let
                  head = builtins.head queue;
                  rest = builtins.tail queue;
                in
                if builtins.hasAttr head.path seen then
                  go {
                    inherit seen;
                    dupes = dupes ++ [
                      {
                        inherit resource;
                        req = head.req;
                      }
                    ];
                    queue = rest;
                  }
                else
                  go {
                    seen = seen // {
                      ${head.path} = true;
                    };
                    inherit dupes;
                    queue = rest;
                  };
          in
          go {
            seen = { };
            dupes = [ ];
            queue = reqPaths;
          }
        ) allPartResources;

        reachablePaths =
          let
            inverseSet = builtins.listToAttrs (
              map (r: {
                name = pathKey r;
                value = true;
              }) uniqueInverseDeps
            );
            inverseFwdClosure = builtins.concatMap (r: getForwardDeps r) uniqueInverseDeps;
            inverseFwdSet = builtins.listToAttrs (
              map (r: {
                name = pathKey r;
                value = true;
              }) inverseFwdClosure
            );
          in
          forwardPaths // inverseSet // inverseFwdSet;

        orphanedWarnings = builtins.filter (
          r: !(builtins.hasAttr (pathKey r) reachablePaths)
        ) allPartResources;

        # A post-hook runs after the package only when it reaches root or a
        # `root.requires` entry through its own dependencies.
        postHookWarnings =
          let
            mainRootPaths = map pathKey ([ rootRes ] ++ packageRequires);
            hookMissingDep =
              hook:
              let
                reached = map pathKey (closureOf (getForwardDeps hook));
              in
              !(builtins.any (p: builtins.elem p reached) mainRootPaths);
          in
          builtins.filter hookMissingDep postHooks;

        packageResultRaw = meta.evaluatePackageDiagnostics {
          inherit packageMeta;
          where = packageWhere;
          inherit
            raw
            evaluatedConfig
            parts
            depsEnrichment
            resolvedDeps
            clusterConfig
            ;
        };
        packageResult = {
          warnings = packageResultRaw.warnings;
          assertions = packageResultRaw.assertions ++ scorecard.errorAssertions scorecardFindings;
        };

        structuralWarnings =
          let
            res = r: "${r.kind}/${r.name}";
            about = rule: r: message: fix: {
              inherit rule;
              object = { inherit (r) kind name; };
              inherit message fix;
            };
          in
          lib.concatLists [
            resolutionWarnings
            (map (
              w:
              about "library.redundantRequires" w.resource
                "${res w.resource} lists '${res w.req}' in requires, and its manifest already references '${res w.req}'. Kix already orders '${res w.resource}' after '${res w.req}'."
                "Remove '${res w.req}' from requires on ${res w.resource}."
            ) redundantRequiresWarnings)
            (map (
              w:
              about "library.duplicateRequires" w.resource
                "${res w.resource} lists '${res w.req}' more than once in requires. Kix ignores the duplicate entry."
                "Remove the duplicate '${res w.req}' entry from requires on ${res w.resource}."
            ) duplicateRequiresWarnings)
            (map (
              r:
              about "library.unreferencedResource" r
                "${res r} is not referenced by root or its dependencies. Kix still deploys ${res r}, and consumers of this instance do not wait for it."
                "Reference ${res r} from root, add it to requires, or remove the unused definition."
            ) orphanedWarnings)
            (map (
              r:
              about "library.postHookUnordered" r
                "Post-hook ${res r} does not depend on root or any resource that root requires, so Kix can apply ${res r} before the package's resources are ready."
                "Reference root or one of its dependencies from ${res r}, or add one to requires on ${res r}."
            ) postHookWarnings)
            availabilityResult.warnings
            (map (named "library.hookWarning") processorWarnings)
            _resourceWarnings
            folderContentWarnings
          ];

        # A known folder (`secrets`, `crds`) renders only resources, so the
        # build leaves out any other typed value in it.
        folderContentWarnings = builtins.concatMap (
          folderName:
          let
            contents = parts.${folderName} or null;
            expected = knownFolders.${folderName}.expectedTypes;
          in
          if builtins.isAttrs contents && !(contents ? _type) then
            map (v: {
              rule = "library.folderValueLeftOut";
              message = "The '${folderName}' set in `build` contains a value with _type '${v._type}', which is not a resource. Kix left this value out of the build because '${folderName}' only holds resources.";
              fix = "Create a resource with a `scope.mk*` builder (such as `scope.mkSecret` or `scope.mkCRD`), or move this value outside '${folderName}' in `build`.";
            }) (builtins.filter (v: !(builtins.elem v._type expected)) (collectTypedAttrs { } contents))
          else
            [ ]
        ) (builtins.attrNames knownFolders);

        diagnostics = meta.combineDiagnostics {
          packageId = packageLib.idOf instCfg.package;
          inherit
            packageMeta
            instanceName
            namespaceName
            metaResult
            packageResult
            structuralWarnings
            ;
        };

      in
      # Force the availability and selector guards with the warnings, so that
      # a workload over its ceiling, or a selector for a workload the
      # instance does not have, fails every build that reads this instance.
      builtins.seq diagnostics.evaluateWarnings (
        builtins.seq (builtins.seq editedGuard (builtins.seq selectorGuard availabilityResult.guard)) (
          let
            view' = mkPackageView {
              inherit (scope') fail;
              inherit
                parts
                instanceName
                namespaceName
                packageMeta
                packageInstance
                evaluatedConfig
                ;
              version = instanceVersion;
              rootOut = (rootRes.out or { }) // packageOut;
              deployRoot = rootRes;
              aliases = if (instCfg.aliases or null) == null then [ ] else instCfg.aliases;
            };
          in
          view'
          // {
            _depLinks = directDepLinks;
            _hookResources = _scopeInjectedResources ++ processorResources;
            _scorecardFindings = scorecardFindings;
            _podNeeds = podNeeds;
            # `{ ns; labels; }` for pods the instance declares with
            # `scope.createdPods`, in the namespace of the scope that declared
            # them. Selectors may match them as they match a rendered pod
            # template.
            _createdPodLabels = map (m: {
              ns = m.namespace;
              inherit (m) labels;
            }) (builtins.filter (m: m.labels != { }) createdPodMarkers);
            _claims = markersOf "kix-claim";
            _diagnostics = {
              warnings = diagnostics.allWarnings;
              assertions = diagnostics.allAssertions;
              inherit (diagnostics) failedAssertions;
            };
          }
        )
      );
}
