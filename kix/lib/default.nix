{
  pkgs,
  lib,
  # The calling flake (`self`), used to record flake-relative pin file paths
  # in image sources.
  self ? null,
  # How Helm charts are fetched and rendered: "placeholder" for the `kix`
  # builder or "nix" for the `nix` builder (see helm.nix).
  helmRoute ? "placeholder",
}:

let
  k8s = import ./core { inherit lib; };
  eval = import ./eval {
    inherit
      lib
      k8s
      helm
      kixlib
      self
      ;
  };
  env = import ./env.nix { inherit lib; };
  fragments = import ./vocab/fragments.nix { inherit lib; };
  helm = import ./helm.nix { inherit lib pkgs helmRoute; };
  rbac = import ./vocab/rbac.nix { inherit lib; };
  kixlib = import ./vocab { inherit lib; };
  meta = import ./meta.nix { inherit lib; };
  scorecard = import ./scorecard.nix { inherit lib; };
  rules = import ./rules { inherit lib; };

  normalize = import ./core/normalize.nix { inherit lib; };

  inherit (normalize) normalizeManifest;

  # Encode colons in the filename because Nix store path names cannot contain
  # them. Resource identity comes from the manifest itself.
  manifestFileName =
    manifest:
    let
      name = manifest.metadata.name or "unnamed";
      kind = manifest.kind or "resource";
    in
    "${builtins.replaceStrings [ ":" ] [ "_" ] name}-${lib.toLower kind}.yaml";

  mkManifest =
    manifest:
    let
      yamlFormat = pkgs.formats.yaml { };
      cleaned = normalizeManifest manifest;
    in
    yamlFormat.generate (manifestFileName manifest) cleaned;

  # Names of library internals that this set exported without a caller
  # outside the library. Each is refused with its change record's id.
  removedInternals = [
    "attachCtxDeep"
    "buildConfigInjections"
    "buildResolutionIndex"
    "discoverBuildDeps"
    "evaluateImportInstance"
    "evaluateInstance"
    "helmTemplateDerivation"
    "isClusterScopedKind"
    "mkActivation"
    "mkImportResource"
    "mkManifest"
    "mkPackageInstance"
    "resolveDeclaredDeps"
    "resolveDepTargets"
    "resourceId"
  ];

  surface = import ./surface.nix { inherit lib; };

  # The helpers cluster definitions get from this file. `surface.nix` adds
  # the ones they share with packages, such as `version`, `image`, and
  # `fail`, from `kixlib`. The CLI reads `version` through mkFlake's
  # `kixLibrary.version`.
  own = {
    inherit (k8s)
      clusterScoped
      mkResource
      extractStoreHash
      nsOf
      ;

    inherit (eval)
      mkImport
      mkImportScope
      mkScope
      mkNamespace
      resolveArg
      callPackagePhase1
      mkLocked
      buildCluster
      interface
      checkPackageOptions
      packageOptionViolations
      ;

    inherit (env) mkEnv;

    inherit (fragments) mergeFragments;

    inherit rbac;

    inherit kixlib;

    inherit (meta) peekPackageMeta;

    inherit scorecard rules;

    inherit (helm)
      fetchHelmChart
      wrapHelmResource
      importChart
      importChartCrds
      helmChart
      ;

    flavors = {
      k3s = ./flavors/k3s.nix;
      kind = ./flavors/kind.nix;
      kubeadm = ./flavors/kubeadm.nix;
      eks = ./flavors/eks.nix;
      gke = ./flavors/gke.nix;
      gke-autopilot = ./flavors/gke-autopilot.nix;
      aks = ./flavors/aks.nix;
      ovh = ./flavors/ovh.nix;
      scaleway = ./flavors/scaleway.nix;
      openshift = ./flavors/openshift.nix;
      rke2 = ./flavors/rke2.nix;
      talos = ./flavors/talos.nix;
    };

    modules = import ../modules { inherit lib; };

    mkManifests =
      cluster:
      let
        manifests = cluster.rawManifests;

        grouped = builtins.groupBy (m: m.metadata.namespace or "_cluster") manifests;

        mkYaml = manifest: {
          filename = manifestFileName manifest;
          drv = mkManifest manifest;
        };

        nsCopyCommands = lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            ns: nsManifests:
            let
              uniqueManifests = builtins.attrValues (
                lib.foldl' (
                  acc: m:
                  let
                    key = "${m.kind or "unknown"}/${m.metadata.name or "unnamed"}";
                  in
                  if acc ? ${key} then acc else acc // { ${key} = m; }
                ) { } nsManifests
              );
              yamls = map mkYaml uniqueManifests;
              copies = lib.concatMapStringsSep "\n" (y: "  cp ${y.drv} $out/${ns}/${y.filename}") yamls;
            in
            ''
                mkdir -p $out/${ns}
              ${copies}''
          ) grouped
        );
      in
      pkgs.runCommand "k8s-manifests-${cluster.name}" { } nsCopyCommands;
  };
in

lib.genAttrs removedInternals (
  name:
  kixlib.fail {
    id = "K9152";
    message = "`kix.${name}` was removed, so Kix stopped evaluation. It was an internal Kix library function with no public replacement.";
    fix = "Remove the reference to `kix.${name}` from your package or cluster definition.";
  }
)
// surface.select {
  audience = "clusters";
  values = kixlib // own;
  inherit own;
}
