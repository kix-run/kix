# Import Helm charts as Kix resources.
#
# Inline use:
#     package = kix.helmChart { repo = "..."; name = "loki"; version = "..."; hash = "..."; };
#   The root is the chart's only Service, else its only workload. For a
#   chart with several, name it: `root = { kind = "Service"; name = "loki"; };`.
#
# Package use:
#     build = { scope, ... }:
#       let resources = scope.helm.importChart { chart = ...; scope = ...; };
#       in resources.mkParts { root = resources.get "Deployment" "foo"; };
#
# `mkParts` exposes every resource through `out.byKind`. For a workload root
# selected by exactly one Service, it also promotes that Service's outputs.
#
# A chart fetch and a chart render take one of two routes, chosen by
# `helmRoute`:
#
# - "placeholder" (the `kix` builder): Nix does not run Helm. A fetch and a
#   render are placeholder derivations of system `kix-helm`, which no Nix
#   machine can build. The `kix` command reads each one whose output
#   evaluation needs, runs the Helm release its spec names, writes the output
#   into Kix's own store, and evaluates again.
# - "nix" (the `nix` builder): a fetch and a render are ordinary derivations
#   that run the same Helm release, and evaluation reads their output through
#   import from derivation.
#
# Both routes build the Helm command line from the same spec, and a chart
# fetch has the same store path under both.

{
  lib,
  # The nixpkgs package set. Only the "nix" route uses it.
  pkgs ? null,
  # "placeholder" or "nix", as described above.
  helmRoute ? "placeholder",
  # Return the resource list a render derivation's output holds. Tests
  # replace it to evaluate a chart import without running Helm.
  readRender ? drv: builtins.fromJSON (builtins.readFile drv),
}:

assert lib.assertOneOf "helmRoute" helmRoute [
  "placeholder"
  "nix"
];

let
  inherit (import ./core/error.nix { inherit lib; }) fail;
  k8s = import ./core { inherit lib; };
  helmDag = import ./helm-dag.nix { inherit lib; };
  workloadKinds = import ./core/workload-kinds.nix { inherit lib; };

  helmVersions = lib.importJSON ./helm-versions.json;

  # The exact Helm release Kix runs for each major version it ships. The kix
  # binary of the same release ships these, and refuses a spec that names a
  # release it does not ship.
  helmReleases = lib.mapAttrs (_: release: release.version) helmVersions;

  helmMajors = lib.sort (a: b: lib.toInt a < lib.toInt b) (builtins.attrNames helmReleases);

  newestHelmMajor = lib.last helmMajors;

  # Return the exact Helm release Kix renders with for the major `helmVersion`.
  helmRelease =
    helmVersion:
    helmReleases.${toString helmVersion} or (fail {
      message = "Helm ${toString helmVersion} is not supported.";
      fix = "Set `helmVersion` to ${lib.concatStringsSep " or " helmMajors}.";
    });

  nixPkgs =
    if pkgs == null then
      fail {
        message = "The nix Helm route needs `pkgs`.";
        fix = "Pass the nixpkgs package set as `pkgs` when you import the Kix library with helmRoute = \"nix\".";
      }
    else
      pkgs;

  # The name of Helm's release archive for each Nix system.
  helmPlatforms = {
    x86_64-linux = "linux-amd64";
    aarch64-linux = "linux-arm64";
    x86_64-darwin = "darwin-amd64";
    aarch64-darwin = "darwin-arm64";
  };

  # Return the official Helm build of major `helmVersion` for the system
  # `pkgs` builds for, from the archive and hash helm-versions.json names.
  # The Kix runtime ships the same builds.
  helmPackage =
    helmVersion:
    let
      release = builtins.seq (helmRelease helmVersion) helmVersions.${toString helmVersion};
      system = nixPkgs.stdenv.hostPlatform.system;
      platform =
        helmPlatforms.${system} or (fail {
          message = "Helm is supported on ${lib.concatStringsSep ", " (builtins.attrNames helmPlatforms)}, not ${system}.";
          fix = "Build this project on one of those systems.";
        });
      tarball = nixPkgs.fetchurl {
        url = "https://get.helm.sh/helm-v${release.version}-${platform}.tar.gz";
        sha256 =
          release.sha256.${system}
            or (fail "kix/lib/helm-versions.json has no hash for Helm ${release.version} on ${system}.");
      };
    in
    nixPkgs.runCommand "helm-${release.version}" { } ''
      mkdir -p $out/bin unpacked
      tar -xzf ${tarball} -C unpacked --strip-components=1
      install -m755 unpacked/helm $out/bin/helm
    '';

  # Set up an empty Helm home, so no user setting or repository changes what
  # Helm does. The CLI gives Helm the same environment.
  helmHome = ''
    export HOME="$(mktemp -d)"
    export HELM_CACHE_HOME="$HOME/cache"
    export HELM_CONFIG_HOME="$HOME/config"
    export HELM_DATA_HOME="$HOME/data"
  '';

  helpers = import ./eval/helpers.nix { inherit lib; };

  # Return true when kind is cluster-scoped and rendered with no namespace.
  isClusterScopedKind = kind: builtins.elem kind helpers.builtInClusterScopedKinds;

  helmAnnotationPrefixes = [
    "meta.helm.sh/"
    "helm.sh/"
    "checksum/"
  ];
  helmLabelKeys = [
    "app.kubernetes.io/managed-by" # Replaced with "kix" by Kix resource builders.
    "helm.sh/chart"
  ];

  isHelmAnnotation = key: builtins.any (prefix: lib.hasPrefix prefix key) helmAnnotationPrefixes;

  stripHelmAnnotations = annotations: lib.filterAttrs (k: _: !(isHelmAnnotation k)) annotations;

  stripHelmLabels = labels: lib.filterAttrs (k: _: !(builtins.elem k helmLabelKeys)) labels;

  # Filter pod template annotations through `stripAnnotations`, and drop
  # server-default rollout strategies that Kubernetes does not persist when
  # `stripStrategy` is true.
  cleanSpec =
    {
      stripAnnotations ? stripHelmAnnotations,
      stripStrategy ? true,
    }:
    spec:
    let
      tmpl = spec.template or null;
      tmplMeta = if tmpl != null then (tmpl.metadata or { }) else { };
      rawTmplAnnotations = tmplMeta.annotations or { };
      tmplAnnotations = if rawTmplAnnotations == null then { } else rawTmplAnnotations;
      cleanedTmplAnnotations = stripAnnotations tmplAnnotations;
      cleanedTmplMeta =
        if tmplAnnotations == { } then
          tmplMeta
        else if cleanedTmplAnnotations == { } then
          builtins.removeAttrs tmplMeta [ "annotations" ]
        else
          tmplMeta // { annotations = cleanedTmplAnnotations; };
      cleanedTmpl =
        if tmpl == null then
          null
        else if cleanedTmplMeta == { } then
          builtins.removeAttrs tmpl [ "metadata" ]
        else
          tmpl // { metadata = cleanedTmplMeta; };

      defaultStrategy = {
        type = "RollingUpdate";
      };
      defaultUpdateStrategy = {
        rollingUpdate = {
          partition = 0;
        };
      };
      specAfterTemplate = if tmpl == null then spec else spec // { template = cleanedTmpl; };
      specAfterStrategy =
        if stripStrategy && (specAfterTemplate.strategy or null) == defaultStrategy then
          builtins.removeAttrs specAfterTemplate [ "strategy" ]
        else
          specAfterTemplate;
      specAfterUpdateStrategy =
        if stripStrategy && (specAfterStrategy.updateStrategy or null) == defaultUpdateStrategy then
          builtins.removeAttrs specAfterStrategy [ "updateStrategy" ]
        else
          specAfterStrategy;
    in
    specAfterUpdateStrategy;

  # A Job that Kubernetes deletes after it finishes looks missing to every
  # comparison with the live cluster, which would run it again. A chart's
  # TTL serves Helm's hook lifecycle, which Kix does not run: a finished Job
  # stays until a later build drops it.
  stripJobTtl =
    kind: spec: if kind == "Job" then builtins.removeAttrs spec [ "ttlSecondsAfterFinished" ] else spec;

  standardFields = [
    "apiVersion"
    "kind"
    "metadata"
    "spec"
    "data"
    "stringData"
  ];

  # Return the `extra` a chart resource needs on top of the fields the
  # wrappers pass by name: the fields other than `metadata`, and the
  # metadata fields such as `finalizers` that the builders take no argument
  # for. Fields the API server sets are dropped, and a Secret without a
  # `type` gets "Opaque", the server default. `ownerReferences` is dropped
  # too. Kix renders a chart offline, where `lookup` returns nothing, so the
  # chart cannot know an owner's uid. An entry without a uid fails at apply,
  # and an entry with a fixed uid names an owner this cluster lacks, so the
  # garbage collector deletes the object. Kix tracks these objects itself.
  chartExtra =
    kind: resource:
    let
      rest = lib.filterAttrs (k: _: !(builtins.elem k standardFields)) resource;
      metadata = lib.filterAttrs (
        k: v:
        v != null
        && !(builtins.elem k [
          "name"
          "namespace"
          "labels"
          "annotations"
          "uid"
          "resourceVersion"
          "generation"
          "creationTimestamp"
          "deletionTimestamp"
          "deletionGracePeriodSeconds"
          "managedFields"
          "selfLink"
          "ownerReferences"
        ])
      ) (resource.metadata or { });
    in
    rest
    // lib.optionalAttrs (kind == "Secret" && !(rest ? type)) { type = "Opaque"; }
    // lib.optionalAttrs (metadata != { }) { inherit metadata; };

in

rec {

  inherit isClusterScopedKind;

  # Fetch a Helm chart from an OCI or HTTP registry. The result is a
  # fixed-output derivation, so Nix computes its path from `hash` and the
  # name alone, and the path is the same under both routes. Under the
  # placeholder route, `kix` pulls the chart with the newest Helm it ships,
  # checks the hash, and adds the file at that path. Under the nix route, the
  # derivation runs the same `helm pull`.
  fetchHelmChart =
    {
      repo,
      name,
      version,
      hash,
    }:
    let
      spec = fetchSpec { inherit repo name version; };
      fixedOutput = {
        name = "helm-chart-${name}-${version}";
        outputHashAlgo = if lib.hasPrefix "sha256-" hash then "sha256" else "sha512";
        outputHash = hash;
        outputHashMode = "flat";
      };
    in
    if helmRoute == "nix" then
      nixPkgs.runCommand fixedOutput.name
        (
          builtins.removeAttrs fixedOutput [ "name" ]
          // {
            nativeBuildInputs = [
              (helmPackage newestHelmMajor)
              nixPkgs.cacert
            ];
            impureEnvVars = lib.fetchers.proxyImpureEnvVars;
            passthru.helmArgs = helmPullArgs spec;
          }
        )
        ''
          ${helmHome}
          mkdir pull
          helm ${lib.escapeShellArgs (helmPullArgs spec)}
          cp pull/* $out
        ''
    else
      derivation (
        fixedOutput
        // {
          system = "kix-helm";
          builder = "kix";
          allowSubstitutes = false;
          kixHelmFetch = builtins.toJSON spec;
        }
      );

  # Return the spec of a chart fetch. The placeholder route hands it to
  # `kix` as JSON, and the nix route turns it into a `helm pull` command line.
  fetchSpec =
    {
      repo,
      name,
      version,
    }:
    {
      specVersion = 1;
      helm = helmRelease newestHelmMajor;
      inherit repo name version;
    };

  # Return the arguments of the `helm pull` that `spec` describes, as the
  # CLI passes them, writing the chart into the directory `pull`.
  helmPullArgs =
    spec:
    [ "pull" ]
    ++ (
      if lib.hasPrefix "oci://" spec.repo then
        [ "${lib.removeSuffix "/" spec.repo}/${spec.name}" ]
      else
        [
          spec.name
          "--repo"
          spec.repo
        ]
    )
    ++ [
      "--version"
      spec.version
      "--destination"
      "pull"
    ];

  # Render a chart with `helm template`. The output is a JSON array with one
  # element per YAML document Helm prints.
  #
  # The spec names the exact Helm release and a `specVersion`, so a new Helm
  # release or a change to how `kix` converts YAML gives a new output path.
  helmTemplateDerivation =
    args:
    let
      spec = renderSpec args;
    in
    if helmRoute == "nix" then
      nixPkgs.runCommand "helm-render-${spec.releaseName}.json"
        {
          nativeBuildInputs = [
            (helmPackage (args.helmVersion or newestHelmMajor))
            nixPkgs.yq-go
          ];
          inherit (spec) values;
          passAsFile = [ "values" ];
          passthru.helmArgs = helmTemplateArgs spec;
        }
        ''
          set -o pipefail
          ${helmHome}
          mkdir work
          cd work
          cp "$valuesPath" values.json
          helm ${lib.escapeShellArgs (helmTemplateArgs spec)} \
            | yq eval-all -o=json '[.]' > $out
        ''
    else
      derivation {
        name = "helm-render-${spec.releaseName}.json";
        system = "kix-helm";
        builder = "kix";
        allowSubstitutes = false;
        preferLocalBuild = true;
        kixHelmSpec = builtins.toJSON spec;
      };

  # Each `helm template` flag that Kix passes itself, with the argument that
  # sets it. A second copy in `extraFlags` would change the render.
  kixOwnedHelmFlags = {
    "--values" = "values";
    "-f" = "values";
    "--namespace" = "namespace";
    "-n" = "namespace";
    "--include-crds" = "includeCrds";
    "--no-hooks" = "includeHooks";
    "--kube-version" = "kubeVersion";
  };

  # Return `extraFlags`, or fail when it repeats a flag Kix passes itself.
  # `failWith` is the caller's `fail`, which names the instance, and
  # `releaseName` names the chart.
  checkExtraFlags =
    {
      failWith ? fail,
      releaseName,
    }:
    extraFlags:
    let
      # An argument may carry string context, such as a dependency's
      # `out.fqdn`, or be a path. Only the lookup key drops them.
      flagOf =
        arg: builtins.head (lib.splitString "=" (builtins.unsafeDiscardStringContext (toString arg)));
      owned = builtins.filter (arg: kixOwnedHelmFlags ? ${flagOf arg}) extraFlags;
      first = flagOf (builtins.head owned);
    in
    if owned == [ ] then
      extraFlags
    else
      failWith {
        id = "K5336";
        message = "extraFlags for chart release ${releaseName} includes ${first}. Kix already manages that helm template flag, so Kix stopped the build.";
        fix = "Remove ${first} from extraFlags and use ${kixOwnedHelmFlags.${first}} instead.";
      };

  # Return the spec of a chart render. The placeholder route hands it to
  # `kix` as JSON, and the nix route turns it into a `helm template` command
  # line with `helmTemplateArgs`, so the two routes pass the same flags.
  renderSpec =
    {
      chart,
      releaseName ? "release",
      namespace ? "default",
      values ? { },
      includeCrds ? true,
      includeHooks ? true,
      # Passed to `--kube-version`. With null, Helm uses its own default.
      kubeVersion ? null,
      # Further `helm template` arguments, one list element per argument.
      extraFlags ? [ ],
      # The Helm major version to render with, as a string such as "3".
      helmVersion ? newestHelmMajor,
      # The caller's `fail`, which names the instance.
      failWith ? fail,
    }:
    {
      specVersion = 1;
      helm = helmRelease helmVersion;
      chart = "${chart}";
      inherit
        releaseName
        namespace
        includeCrds
        includeHooks
        kubeVersion
        ;
      extraFlags = checkExtraFlags { inherit failWith releaseName; } extraFlags;
      # Without the string context of dependency outputs in `values`, a
      # dependency's manifest change does not re-render the chart. `deps`
      # and `networkDeps` record those dependencies instead.
      values = builtins.unsafeDiscardStringContext (builtins.toJSON values);
    };

  # Return the arguments of the `helm template` that `spec` describes, in the
  # order the CLI passes them (`render` in cli/kix-core/src/eval/helm.rs). The
  # values file is `values.json` in the working directory.
  helmTemplateArgs =
    spec:
    [
      "template"
      spec.releaseName
      spec.chart
      "--values"
      "values.json"
    ]
    ++ lib.optionals (spec.namespace != null) [
      "--namespace"
      spec.namespace
    ]
    ++ lib.optional spec.includeCrds "--include-crds"
    ++ lib.optional (!spec.includeHooks) "--no-hooks"
    ++ lib.optionals (spec.kubeVersion != null) [
      "--kube-version"
      spec.kubeVersion
    ]
    ++ spec.extraFlags;

  # Render a chart's CRDs and wrap them as cluster-scoped resources.
  importChartCrds =
    {
      chart,
      scope,
      releaseName ? "release",
      values ? { },
      helmVersion ? newestHelmMajor,
    }:
    let
      raw = readRender (helmTemplateDerivation {
        inherit
          chart
          releaseName
          values
          helmVersion
          ;
        includeHooks = false;
        kubeVersion = "1.32.0";
      });
      crds = builtins.filter (
        r: r != null && builtins.isAttrs r && (r.kind or "") == "CustomResourceDefinition"
      ) raw;
    in
    map (
      r:
      wrapHelmResource {
        inherit scope;
        resource = r;
      }
    ) crds;

  # Wrap a parsed JSON resource into a Kix resource through scope.
  wrapHelmResource =
    { scope, resource }:
    let
      kind = resource.kind or (fail "helm resource missing 'kind'");
      apiVersion = resource.apiVersion or (fail "helm resource missing 'apiVersion'");
      meta = resource.metadata or { };
      name = meta.name or (fail "helm resource missing 'metadata.name'");
      resourceNs = meta.namespace or null;

      rawAnnotations =
        let
          a = meta.annotations or { };
        in
        if a == null then { } else a;
      rawLabels =
        let
          l = meta.labels or { };
        in
        if l == null then { } else l;

      cleanedAnnotations = stripHelmAnnotations rawAnnotations;
      cleanedLabels = stripHelmLabels rawLabels;

      extra = chartExtra kind resource;

      # Preserve a resource's explicit namespace when it differs from the scope
      # namespace.
      hasForeignNs = resourceNs != null && resourceNs != scope.namespaceName;
      effectiveScope = if hasForeignNs then scope.forNamespace resourceNs else scope;
      mkFn = if isClusterScopedKind kind then scope.mkClusterResource else effectiveScope.mkResource;
    in
    mkFn (
      {
        inherit apiVersion kind name;
      }
      // lib.optionalAttrs (cleanedAnnotations != { }) { annotations = cleanedAnnotations; }
      // lib.optionalAttrs (cleanedLabels != { }) { labels = cleanedLabels; }
      // lib.optionalAttrs (resource ? spec) { spec = stripJobTtl kind (cleanSpec { } resource.spec); }
      // lib.optionalAttrs (resource ? data) { data = resource.data; }
      // lib.optionalAttrs (resource ? stringData) { stringData = resource.stringData; }
      // lib.optionalAttrs (extra != { }) { inherit extra; }
    );

  # Render a chart with `helm template` and return a resource collection for use
  # inside a package's `build` function.
  importChart =
    {
      chart,
      scope,
      values ? { },
      releaseName ? "release",
      namespace ? scope.namespaceName,
      includeCrds ? true,
      includeHooks ? true,
      extraFlags ? [ ],
      kubeVersion ? null,
      # The Helm major version to render with, as a string such as "3".
      helmVersion ? newestHelmMajor,

      strip ? { },
      preserveAnnotationPrefixes ? [ ],

      patchResources ? lib.id,

      # Extra intra-chart dependency edges `{ from = { kind; name; }; to = { kind; name; }; }`
      # injected before wrapping when DAG reconstruction cannot infer them from
      # manifest references. `from` depends on `to`.
      extraEdges ? [ ],

      # Context-carrying values (such as `loki.out.fqdn`) injected into Helm
      # workloads as `_helmNetworkDeps` so `edgeAnalysis.analyzeEdges` discovers
      # their egress dependencies. The dependency must also be declared in the
      # `build` function arguments so its Services appear in `serviceRegistry`.
      # Use this for values that `deps` does not collect automatically, such as
      # nested `dep.out.byKind` outputs.
      networkDeps ? [ ],

      # Cross-package DI dependencies referenced by the chart's manifests.
      # Context-carrying strings at `dep.out.*` are merged into `networkDeps`.
      deps ? [ ],

      # Scorecard findings the package accepts on the chart's objects:
      # `accept."<Kind>/<name>" = [ { rule; container; reason; } ]`. Each
      # list is the `accept` argument of the builder that wraps the object.
      accept ? { },

      # What the package says about each custom kind the chart ships or
      # renders, as `scope.mkCRD` says it: `kinds.<Kind> = { holdsData;
      # replaceOnChange; }`. Each answer applies to the handle
      # `crds.<Kind>` builds custom resources with and to the chart's own
      # objects of that kind. A key `"<group>/<Kind>"` names a kind that
      # the chart has in more than one group.
      kinds ? { },
    }:
    let
      doStripAnnotations = strip.helmAnnotations or true;
      doStripLabels = strip.helmLabels or true;
      doStripStrategy = strip.defaultStrategy or true;

      effectiveStripAnnotations =
        annotations:
        if !doStripAnnotations then
          annotations
        else
          lib.filterAttrs (
            k: _:
            !(isHelmAnnotation k) || builtins.any (prefix: lib.hasPrefix prefix k) preserveAnnotationPrefixes
          ) annotations;

      effectiveStripLabels = labels: if !doStripLabels then labels else stripHelmLabels labels;

      effectiveCleanSpec = cleanSpec {
        stripAnnotations = effectiveStripAnnotations;
        stripStrategy = doStripStrategy;
      };

      # Collect context-carrying strings from each dependency's top-level `out`
      # attributes so the network policy generator discovers cross-package
      # egress when a chart interpolates them. Nested values such as
      # `dep.out.byKind` must be passed through `networkDeps`.
      depContextValues = builtins.concatMap (
        dep:
        let
          outAttrs = dep.out or { };
        in
        builtins.filter (v: builtins.isString v && builtins.getContext v != { }) (
          builtins.attrValues outAttrs
        )
      ) deps;

      effectiveNetworkDeps = networkDeps ++ depContextValues;

      # Wrap a single resource with the effective strip settings and inferred requires.
      wrapResource =
        {
          resource,
          requires ? [ ],
        }:
        let
          kind = resource.kind or (fail "helm resource missing 'kind'");
          apiVersion = resource.apiVersion or (fail "helm resource missing 'apiVersion'");
          meta = resource.metadata or { };
          name = meta.name or (fail "helm resource missing 'metadata.name'");
          resourceNs = meta.namespace or null;

          rawAnnotations =
            let
              a = meta.annotations or { };
            in
            if a == null then { } else a;
          rawLabels =
            let
              l = meta.labels or { };
            in
            if l == null then { } else l;

          cleanedAnnotations = effectiveStripAnnotations rawAnnotations;
          cleanedLabels = effectiveStripLabels rawLabels;

          extra = chartExtra kind resource;

          hasForeignNs = resourceNs != null && resourceNs != scope.namespaceName;
          effectiveScope = if hasForeignNs then scope.forNamespace resourceNs else scope;

          # Route workloads through scope.mkHelmWorkload to generate network
          # policies and run pod-spec validators without requiring DI-tracked
          # resource names. mkHelmWorkload reads `spec.selector` and
          # `spec.template`, so it covers only the kinds that have both.
          isWorkload = builtins.elem kind workloadKinds.selectorKinds;
          mkFn =
            if isClusterScopedKind kind then
              scope.mkClusterResource
            else if isWorkload then
              effectiveScope.mkHelmWorkload
            else
              effectiveScope.mkResource;

          commonArgs = {
            inherit apiVersion kind name;
          }
          // lib.optionalAttrs (requires != [ ]) { inherit requires; }
          // lib.optionalAttrs (cleanedAnnotations != { }) { annotations = cleanedAnnotations; }
          // lib.optionalAttrs (cleanedLabels != { }) { labels = cleanedLabels; }
          // lib.optionalAttrs (resource ? spec) {
            spec = stripJobTtl kind (effectiveCleanSpec resource.spec);
          }
          // lib.optionalAttrs (resource ? data) { data = resource.data; }
          // lib.optionalAttrs (resource ? stringData) { stringData = resource.stringData; }
          // lib.optionalAttrs (extra != { }) { inherit extra; };
        in
        builtins.deepSeq absentAccept (
          mkFn (
            commonArgs
            # Attach cross-package network dependencies so `edgeAnalysis.analyzeEdges`
            # discovers their egress edges from the workload JSON.
            // lib.optionalAttrs (isWorkload && effectiveNetworkDeps != [ ]) {
              _helmNetworkDeps = effectiveNetworkDeps;
            }
            // lib.optionalAttrs (acceptByObject ? "${kind}/${name}") {
              accept = acceptByObject."${kind}/${name}";
            }
            // lib.optionalAttrs (declarationOf resource != null) {
              _crd = declarationOf resource;
            }
          )
          # Every object carries the entries for objects the chart did not
          # render, so the instance sees them whichever objects it ships.
          // lib.optionalAttrs (absentAccept != [ ]) { _acceptAbsent = absentAccept; }
        );

      templateDrv = helmTemplateDerivation {
        failWith = scope.fail or fail;
        inherit
          chart
          releaseName
          namespace
          values
          includeCrds
          includeHooks
          extraFlags
          kubeVersion
          helmVersion
          ;
      };

      rawResources = readRender templateDrv;

      isTestHook =
        r:
        let
          annotations = r.metadata.annotations or { };
          hookVal = annotations."helm.sh/hook" or "";
        in
        lib.hasInfix "test" hookVal;

      expandedResources = builtins.concatMap (
        r:
        if
          r != null && builtins.isAttrs r && (r.kind or "") == "List" && builtins.isList (r.items or null)
        then
          r.items
        else
          [ r ]
      ) rawResources;

      filteredResources = builtins.filter (
        r:
        r != null
        && builtins.isAttrs r
        && r != { }
        && r ? kind
        && r ? metadata
        && builtins.isAttrs r.metadata
        && r.metadata ? name
        && !(isTestHook r)
      ) expandedResources;

      patchedResources = patchResources filteredResources;

      inferredEdges = helmDag.inferEdges patchedResources;

      rawByKindName = builtins.listToAttrs (
        map (r: {
          name = helmDag.resourceId r;
          value = r;
        }) patchedResources
      );
      resolvedExtraEdges = map (
        e:
        let
          fromId = "${e.from.kind}/${e.from.name}";
          toId = "${e.to.kind}/${e.to.name}";
        in
        assert
          rawByKindName ? ${fromId}
          || fail "importChart: extraEdges: no resource ${fromId} in chart ${releaseName}";
        assert
          rawByKindName ? ${toId}
          || fail "importChart: extraEdges: no resource ${toId} in chart ${releaseName}";
        {
          from = rawByKindName.${fromId};
          to = rawByKindName.${toId};
          type = "extra";
        }
      ) extraEdges;

      rawEdges = inferredEdges ++ resolvedExtraEdges;
      rawDepsMap = helmDag.buildDepsMap rawEdges;

      chartLabel = "scope.helm.importChart (${releaseName}) in ${namespace}/${
        scope.instanceName or releaseName
      }";
      failChart = scope.fail or fail;

      # The groups of each kind the chart ships a CustomResourceDefinition
      # for or renders an object of, by kind.
      groupsByKind =
        let
          ofCrd =
            r:
            lib.optional ((r.kind or "") == "CustomResourceDefinition" && r ? spec.names.kind) {
              kind = r.spec.names.kind;
              group = r.spec.group or "";
            };
          ofObject =
            r:
            let
              apiVersion = r.apiVersion or "";
            in
            lib.optional (lib.hasInfix "/" apiVersion) {
              inherit (r) kind;
              group = builtins.head (lib.splitString "/" apiVersion);
            };
        in
        builtins.mapAttrs (_: entries: lib.unique (map (e: e.group) entries)) (
          builtins.groupBy (e: e.kind) (
            builtins.concatMap ofObject patchedResources ++ builtins.concatMap ofCrd patchedResources
          )
        );

      # Return the key of `kindDeclarations` for the kind `kind` in the API
      # group `group`.
      kindKey = group: kind: "${group}/${kind}";

      # Return how `key`, a key of the attribute set `attr`, is written in
      # Nix: `kinds.Widget` or `kinds."example.com/Widget"`.
      keyLabel = attr: key: if lib.hasInfix "/" key then "${attr}.\"${key}\"" else "${attr}.${key}";

      # Return `{ group; kind; }` for `key`, a key of `kinds` or `crds`
      # (`attr`) that names a custom kind as `<Kind>` or as
      # `"<group>/<Kind>"`. `groupsOf` gives, by kind, the groups the
      # attribute set can hold: every group the chart uses for `kinds`, and
      # the groups of the shipped CRDs for `crds`. A bare kind with more than
      # one group, and a key that matches no group, stop the build. Both
      # attribute sets resolve their keys here, so they agree on what a key
      # names.
      resolveKindKey =
        { attr, groupsOf }:
        key:
        let
          parts = lib.splitString "/" key;
          kind = lib.last parts;
          groups = groupsOf.${kind} or [ ];
          keyGroup = lib.concatStringsSep "/" (lib.init parts);
          label = keyLabel attr key;
          notInChart = failChart {
            message = "${label} on ${chartLabel}: the chart has no CustomResourceDefinition or rendered resource matching `${key}`, so Kix stopped the build.";
            fix = "Check the spelling, capitalization, and API group of `${key}`, or remove `${label}`. Built-in Kubernetes kinds do not use `${attr}`.";
          };
          group =
            if lib.hasInfix "/" key then
              if builtins.elem keyGroup groups then keyGroup else notInChart
            else if groups == [ ] then
              notInChart
            else if builtins.length groups > 1 then
              failChart {
                id = "K6655";
                message = "${label} on ${chartLabel}: the chart has kind ${kind} in more than one API group (${builtins.concatStringsSep ", " groups}), so Kix cannot tell which group `${label}` refers to and stopped the build.";
                fix = "Use ${
                  builtins.concatStringsSep " or " (map (g: "`${keyLabel attr (kindKey g kind)}`") groups)
                } instead of `${label}`.";
              }
            else
              builtins.head groups;
        in
        {
          inherit group kind;
        };

      # `kinds`, checked: each kind's declaration as the typed CRD builders
      # pass it to the custom resources they build.
      kindDeclarations =
        if !builtins.isAttrs kinds then
          failChart {
            message = "${chartLabel}: `kinds` must be an attribute set keyed by resource kind, got ${builtins.typeOf kinds}. Kix stopped the build.";
            fix = "Set `kinds` to an attribute set such as `kinds.<Kind> = { holdsData = true; };`.";
          }
        else
          let
            entries = lib.mapAttrsToList (
              key: declaration:
              let
                label = keyLabel "kinds" key;
                declaredBy = "${label} on ${chartLabel}";
                inherit
                  (resolveKindKey {
                    attr = "kinds";
                    groupsOf = groupsByKind;
                  } key)
                  group
                  kind
                  ;
                unknown = builtins.attrNames (
                  removeAttrs declaration [
                    "holdsData"
                    "replaceOnChange"
                  ]
                );
              in
              if !builtins.isAttrs declaration then
                failChart {
                  message = "${declaredBy} must be an attribute set, got ${builtins.typeOf declaration}. Kix stopped the build.";
                  fix = "Set `${label}` to an attribute set with `holdsData` or `replaceOnChange`, such as `${label} = { holdsData = true; };`.";
                }
              else if unknown != [ ] then
                failChart {
                  message = "${declaredBy} sets ${
                    if builtins.length unknown == 1 then "an unknown attribute" else "unknown attributes"
                  }: ${builtins.concatStringsSep ", " unknown}. Kix stopped the build.";
                  fix = "Check the spelling or remove ${builtins.concatStringsSep ", " unknown}. `${label}` accepts only `holdsData` and `replaceOnChange`.";
                }
              else
                {
                  inherit label;
                  target = kindKey group kind;
                  value = {
                    inherit declaredBy;
                    controllers = [ ];
                    holdsData = k8s.validateHoldsData {
                      fail = failChart;
                      inherit declaredBy group kind;
                      required = false;
                    } (declaration.holdsData or null);
                    replaceOnChange = k8s.validateReplaceOnChange {
                      fail = failChart;
                      inherit declaredBy group kind;
                    } (declaration.replaceOnChange or null);
                  };
                }
            ) kinds;
            # Two keys for one kind, such as `Widget` and `"example.com/Widget"`,
            # would leave one of them unused.
            duplicates = lib.filterAttrs (_: es: builtins.length es > 1) (
              builtins.groupBy (e: e.target) entries
            );
          in
          if duplicates != { } then
            let
              target = builtins.head (builtins.attrNames duplicates);
              keys = map (e: "`${e.label}`") duplicates.${target};
            in
            failChart {
              message = "${chartLabel}: ${builtins.concatStringsSep " and " keys} both describe ${target}, so Kix stopped the build.";
              fix = "Keep only one of ${builtins.concatStringsSep " and " keys} (merge their settings if needed).";
            }
          else
            builtins.listToAttrs (map (e: lib.nameValuePair e.target e.value) entries);

      # The declaration of `raw`'s kind in `kinds`, or null. Only a custom
      # kind carries one.
      declarationOf =
        raw:
        let
          apiVersion = raw.apiVersion or "";
          group = builtins.head (lib.splitString "/" apiVersion);
        in
        if lib.hasInfix "/" apiVersion && k8s.facts.isForeignGroup apiVersion then
          kindDeclarations.${kindKey group (raw.kind or "")} or null
        else
          null;

      acceptByObject =
        if builtins.isAttrs accept then
          accept
        else
          (scope.fail or fail) {
            message = "importChart (${releaseName}): `accept` must be an attribute set keyed by `<Kind>/<name>`, got ${builtins.typeOf accept}. Kix stopped evaluation.";
            fix = "Key each list of accepted findings by resource, such as `accept.\"<Kind>/<name>\" = [ { rule = \"reliability.hasLivenessProbe\"; reason = \"...\"; } ];`.";
          };

      # The checked entries of `accept` for objects the chart did not
      # render, as `{ kind; name; accept; absent = true; }`. The scorecard
      # reports each as an unused acceptance.
      absentAccept = map (
        key:
        let
          parts = lib.splitString "/" key;
          object = {
            kind = builtins.head parts;
            name = lib.concatStringsSep "/" (builtins.tail parts);
          };
        in
        if builtins.length parts < 2 || object.kind == "" || object.name == "" then
          (scope.fail or fail) {
            message = "importChart (${releaseName}): invalid `accept` key `${key}`. Each key must identify a chart resource as `<Kind>/<name>`, so Kix stopped evaluation.";
            fix = "Include the resource kind and name in the key, such as `accept.\"Deployment/${key}\"`.";
          }
        else
          object
          // {
            absent = true;
            accept = scope._checkAccept "importChart (${releaseName})" (object // { accept = accept.${key}; });
          }
      ) (builtins.filter (key: !(rawByKindName ? ${key})) (builtins.attrNames acceptByObject));

      indexByRawId = builtins.listToAttrs (
        lib.imap0 (i: raw: {
          name = helmDag.resourceId raw;
          value = i;
        }) patchedResources
      );

      # Check every entry of `kinds`, also those no object uses.
      kindsChecked = builtins.deepSeq (builtins.mapAttrs (
        _: d: builtins.seq d.holdsData d.replaceOnChange
      ) kindDeclarations) true;

      # Wrap each resource with its DAG-inferred requires. Looking up
      # dependencies in `wrappedResources` by index is safe because Kubernetes
      # resource dependencies are acyclic.
      wrappedResources =
        assert kindsChecked;
        map (
          raw:
          let
            rawId = helmDag.resourceId raw;
            depIds = rawDepsMap.${rawId} or [ ];
            requires = builtins.concatMap (
              depId:
              if indexByRawId ? ${depId} then
                [ (builtins.elemAt wrappedResources indexByRawId.${depId}) ]
              else
                [ ]
            ) depIds;
          in
          wrapResource {
            resource = raw;
            inherit requires;
          }
        ) patchedResources;

      wrappedEdges = builtins.concatMap (
        e:
        let
          fromId = helmDag.resourceId e.from;
          toId = helmDag.resourceId e.to;
        in
        if indexByRawId ? ${fromId} && indexByRawId ? ${toId} then
          [
            {
              from = builtins.elemAt wrappedResources indexByRawId.${fromId};
              to = builtins.elemAt wrappedResources indexByRawId.${toId};
              inherit (e) type;
            }
          ]
        else
          [ ]
      ) rawEdges;

      # Build the resource collection recursively so `replaceResource` returns a
      # new collection with the replacement applied to lookups, `mkParts`, and
      # DAG queries.
      mkResourceCollection =
        replacements:
        let
          isReplacedKey = key: replacements ? ${key};
          isReplaced = r: isReplacedKey "${r.kind}/${r.name}";

          # The `accept` entries of chart objects the package replaced. An
          # entry does not pass to the replacement, so the scorecard reports
          # each as an unused acceptance.
          replacedAccept = builtins.concatMap (
            r:
            lib.optional (isReplaced r && (r._accept or [ ]) != [ ]) {
              inherit (r) kind name;
              accept = r._accept;
              absent = true;
              replaced = true;
            }
          ) wrappedResources;

          effectiveResources = map (
            r:
            r
            // lib.optionalAttrs (replacedAccept != [ ]) {
              _acceptAbsent = (r._acceptAbsent or [ ]) ++ replacedAccept;
            }
          ) ((builtins.filter (r: !(isReplaced r)) wrappedResources) ++ (builtins.attrValues replacements));

          # Drop edges touching a replaced resource. The caller wires the
          # replacement's `requires` directly.
          effectiveEdges = builtins.filter (e: !(isReplaced e.from) && !(isReplaced e.to)) wrappedEdges;

          effectiveDepsMap = builtins.foldl' (
            acc: edge:
            let
              key = edge.from.outPath;
              existing = acc.${key} or [ ];
            in
            acc // { ${key} = existing ++ [ edge.to ]; }
          ) { } effectiveEdges;

          effectiveDepTargetIds = lib.unique (map (e: "${e.to.kind}/${e.to.name}") effectiveEdges);

          # Build a handle for every CRD the chart ships, shaped like the one
          # `scope.mkCRD` returns: the CRD resource with `cr` and `mkCR` under
          # `out`. Each builder adds the CRD and all chart workloads to
          # `requires` so consumer CRs wait for the CRD and any admission or
          # conversion webhook.
          chartCrds = builtins.filter (r: r.kind == "CustomResourceDefinition") effectiveResources;

          chartWorkloads = builtins.filter (r: builtins.elem r.kind helmDag.workloadKinds) effectiveResources;

          instanceLabel = "${namespace}/${scope.instanceName or releaseName}";

          mkCrdBuilder =
            crdRes:
            let
              spec = crdRes.rawManifest.spec or { };
              group = spec.group or null;
              crKind = spec.names.kind or null;
              crdScope = spec.scope or "Namespaced";
              versions = spec.versions or [ ];
              storage = builtins.filter (v: (v.storage or false) == true) versions;
              version =
                if storage != [ ] then
                  (builtins.head storage).name
                else if versions != [ ] then
                  (builtins.head versions).name
                else
                  null;
            in
            if group == null || crKind == null || version == null then
              null
            else
              let
                declared = kindDeclarations.${kindKey group crKind} or { };
                builders = k8s.mkCRDBuilders {
                  crdOrRef = crdRes;
                  extraRequires = chartWorkloads;
                  holdsData = declared.holdsData or null;
                  replaceOnChange = declared.replaceOnChange or null;
                  kind = crKind;
                  servedVersions = map (v: v.name) (builtins.filter (v: v.served or true) versions);
                  declaredBy = "the chart's CustomResourceDefinition ${crdRes.name} in ${instanceLabel}";
                  inherit group version crdScope;
                };
                movedUnderOut = name: {
                  id = "K5888";
                  message = "Chart CRD '${crdRes.name}' in ${instanceLabel} moved `${name}` to `out.${name}` to match scope.mkCRD, so Kix stopped the build.";
                  fix = "Use `crds.${crKind}.out.${name}` instead, or pass the CRD directly to `scope.mkCR`.";
                };
              in
              crdRes
              // {
                out = crdRes.out // builders;
                mkCR = _: _: fail (movedUnderOut "mkCR");
                cr = _: fail (movedUnderOut "cr");
              };

          # The handle of each CRD the chart ships, by `kindKey`.
          crdHandles = builtins.listToAttrs (
            builtins.concatMap (
              crdRes:
              let
                builder = mkCrdBuilder crdRes;
                spec = crdRes.rawManifest.spec or { };
              in
              lib.optional (builder != null) {
                name = kindKey spec.group spec.names.kind;
                value = builder;
              }
            ) chartCrds
          );

          # The groups of the CRDs the chart ships, by kind.
          crdGroupsByKind = builtins.mapAttrs (_: map (e: e.group)) (
            builtins.groupBy (e: e.kind) (
              map (
                target:
                let
                  parts = lib.splitString "/" target;
                in
                {
                  kind = lib.last parts;
                  group = lib.concatStringsSep "/" (lib.init parts);
                }
              ) (builtins.attrNames crdHandles)
            )
          );

          # `crds`: each handle under its bare kind, or under
          # `"<group>/<Kind>"` when the chart ships CRDs of the kind in more
          # than one API group. The bare kind of such a kind stays as a key
          # whose value stops the build and names the keys to use instead.
          crdBuilders = builtins.listToAttrs (
            builtins.concatMap (
              target:
              let
                kind = lib.last (lib.splitString "/" target);
                handleOf =
                  key:
                  let
                    resolved = resolveKindKey {
                      attr = "crds";
                      groupsOf = crdGroupsByKind;
                    } key;
                  in
                  crdHandles.${kindKey resolved.group resolved.kind};
                keys =
                  if builtins.length crdGroupsByKind.${kind} > 1 then
                    [
                      target
                      kind
                    ]
                  else
                    [ kind ];
              in
              map (key: lib.nameValuePair key (handleOf key)) keys
            ) (builtins.attrNames crdHandles)
          );
        in
        rec {
          all = effectiveResources;

          # Return the resource matching kind and name, or fail if not found.
          get =
            kind: name:
            let
              matches = builtins.filter (r: r.kind == kind && r.name == name) effectiveResources;
            in
            if matches == [ ] then
              fail "importChart: no resource found with kind=${kind} name=${name} in chart ${releaseName}"
            else
              builtins.head matches;

          # Return the resource matching kind and name, or null if not found.
          find =
            kind: name:
            let
              matches = builtins.filter (r: r.kind == kind && r.name == name) effectiveResources;
            in
            if matches == [ ] then null else builtins.head matches;

          # Return all resources of the given kind.
          byKind = kind: builtins.filter (r: r.kind == kind) effectiveResources;

          workloads = builtins.filter (r: builtins.elem r.kind helmDag.workloadKinds) effectiveResources;

          # Return all resources except those in `resources`.
          excluding =
            resources:
            let
              excludePaths = map (r: r.outPath) resources;
            in
            builtins.filter (r: !(builtins.elem r.outPath excludePaths)) effectiveResources;

          attrs = builtins.listToAttrs (
            map (r: {
              name = "${lib.toLower r.kind}-${r.name}";
              value = r;
            }) effectiveResources
          );

          # Return the inferred internal dependencies for a wrapped resource.
          depsOf = resource: effectiveDepsMap.${resource.outPath} or [ ];

          edges = effectiveEdges;

          crds = crdBuilders;

          # Return a new collection with the named chart resource replaced by
          # `newResource`. Inbound DAG edges to the replaced resource are
          # dropped, while outbound dependencies remain reachable through
          # `mkParts`.
          replaceResource =
            kind: name: newResource:
            let
              key = "${kind}/${name}";
            in
            if !(builtins.any (r: r.kind == kind && r.name == name) wrappedResources) then
              fail "importChart: replaceResource: no resource ${key} in chart ${releaseName}"
            else
              mkResourceCollection (replacements // { ${key} = newResource; });

          autoRoot = helmDag.pickRoot releaseName effectiveResources;

          # Build a parts attrset where `root` requires all DAG entry points
          # and exposes chart resources under `out.byKind`. When a workload root
          # is selected by a single Service, promote that Service's outputs onto
          # `root.out`.
          mkParts =
            {
              root,
              extraParts ? { },
              extraRequires ? [ ],
              out ? { },
            }:
            let
              # Non-root resources that no other chart resource depends on.
              dagRootRequires = builtins.filter (
                r: r.outPath != root.outPath && !(builtins.elem "${r.kind}/${r.name}" effectiveDepTargetIds)
              ) effectiveResources;

              allRequires = dagRootRequires ++ extraRequires;

              byKindLookup = builtins.foldl' (
                acc: r:
                acc
                // {
                  ${r.kind} = (acc.${r.kind} or { }) // {
                    ${r.name} = r;
                  };
                }
              ) { } effectiveResources;

              matchingServices =
                if helmDag.isWorkloadKind root.kind then
                  map (e: e.from) (
                    builtins.filter (
                      e: e.type == "selects" && e.from.kind == "Service" && e.to.outPath == root.outPath
                    ) effectiveEdges
                  )
                else
                  [ ];

              promotedServiceOut =
                if root.kind == "Service" then
                  { }
                else if builtins.length matchingServices == 1 then
                  builtins.intersectAttrs {
                    name = null;
                    fqdn = null;
                    selector = null;
                    ports = null;
                    url = null;
                  } (builtins.head matchingServices).out
                else
                  { };

              autoOut =
                promotedServiceOut
                // {
                  byKind = byKindLookup;
                }
                // lib.optionalAttrs (crdBuilders != { }) {
                  crds = crdBuilders;
                };

              effectiveOut = autoOut // out;
              collision = helpers.mergeCollide {
                inherit (scope) fail;
                error = names: {
                  message =
                    if names == "root" then
                      "importChart (${releaseName}): `extraParts` cannot define `root`, because `mkParts` builds `root` itself."
                    else
                      "importChart (${releaseName}): `extraParts` defines ${names}, which collides with a resource part rendered by the chart.";
                  fix =
                    if names == "root" then
                      "Remove `root` from `extraParts`, and pass `root`, `extraRequires`, or `out` directly to `mkParts`."
                    else
                      "Rename ${names} in `extraParts`.";
                };
              };
            in
            collision (collision attrs extraParts) {
              root = {
                resource = root;
                requires = allRequires;
                out = effectiveOut;
              };
            };
        };

      resourceCollection = mkResourceCollection { };
    in
    resourceCollection;

  # Build an inline chart package with a `values` option. Uses `root = { kind; name; }`
  # when provided, or `autoRoot` otherwise.
  helmChart =
    {
      repo,
      name,
      version,
      hash,
      releaseName ? name,
      root ? null,
      includeCrds ? true,
      includeHooks ? true,
      kubeVersion ? null,
      extraFlags ? [ ],
      strip ? { },
      preserveAnnotationPrefixes ? [ ],
      patchResources ? lib.id,
      extraEdges ? [ ],
      # Scorecard findings accepted on the chart's objects, as `importChart`
      # takes them.
      accept ? { },
      # What the package says about each custom kind of the chart, as
      # `importChart` takes it.
      kinds ? { },
      # The Helm major version to render with, as a string such as "3".
      helmVersion ? newestHelmMajor,
      # Extra meta merged over the defaults, e.g. `metaExtra.unsafe =
      # [ "raw-pvc" ]` for charts that render their own PVCs.
      metaExtra ? { },
    }:
    {
      scope,
      lib,
      ...
    }:
    {
      meta = {
        isHelm = true;
        inherit version;
      }
      // metaExtra;

      options.values = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        description = "Helm values for the chart.";
      };

      build =
        { config, scope, ... }:
        let
          chart = fetchHelmChart {
            inherit
              repo
              name
              version
              hash
              ;
          };
          resources = importChart {
            inherit
              chart
              scope
              releaseName
              includeCrds
              includeHooks
              kubeVersion
              extraFlags
              strip
              preserveAnnotationPrefixes
              patchResources
              extraEdges
              accept
              kinds
              helmVersion
              ;
            values = config.values or { };
          };
        in
        resources.mkParts {
          root = if root == null then resources.autoRoot else resources.get root.kind root.name;
        };
    };
}
