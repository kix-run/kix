# List every name in the three sets called `kix`, and the sets that offer it.
#
# - `packages` is the `kix` argument of a package function
#   (`vocab/default.nix`).
# - `clusters` is the library a cluster definition reads as `kix.lib`
#   (`kix/lib/default.nix`).
# - `modules` is the `kix` argument of a cluster module
#   (`eval/cluster.nix`).
#
# Each builder passes `select` the values it has, and a set holds exactly the
# names this file gives it. A builder that defines a name this file does not
# list stops evaluation, so a helper reaches a set only through this list.
{ lib }:
let
  packages = [ "packages" ];
  clusters = [ "clusters" ];
  known = [
    "packages"
    "clusters"
    "modules"
  ];
  everywhere = known;

  audiences = {
    # The library version and the version comparisons.
    version = everywhere;
    versionAtLeast = everywhere;
    versionAtMost = everywhere;
    versionOfTag = everywhere;

    # Name an object that Kix does not build, such as a Secret in `env`.
    untrackedRef = everywhere;

    # Declare an import and a cluster interface.
    mkImport = [
      "clusters"
      "modules"
    ];
    interface = [
      "clusters"
      "modules"
    ];

    # Errors, images, pins, and cloud identities.
    fail = packages ++ clusters;
    image = packages ++ clusters;
    pins = packages ++ clusters;
    cloudIdentity = packages ++ clusters;

    # A package reads `effectiveSeverity` here. A cluster definition gets
    # the scorecard evaluator, which `kix/lib/default.nix` supplies.
    scorecard = packages ++ clusters;

    # The package vocabulary (`vocab/`).
    alerts = packages;
    argValues = packages;
    availability = packages;
    checkSecretKeys = packages;
    checksums = packages;
    contracts = packages;
    durations = packages;
    endpoints = packages;
    expose = packages;
    facts = packages;
    healthCheck = packages;
    httpRoute = packages;
    ingress = packages;
    keep = packages;
    keyValues = packages;
    keys = packages;
    loginSecrets = packages;
    mergeArgs = packages;
    mergeEnv = packages;
    mergeGuarded = packages;
    mkEnvVars = packages;
    monitor = packages;
    mount = packages;
    operandPolicy = packages;
    options = packages;
    parseQuantity = packages;
    port = packages;
    providedLoadBalancerClass = packages;
    reconcileErrorsAlert = packages;
    schedules = packages;
    service = packages;
    storage = packages;
    targetDownExpr = packages;
    tolerations = packages;
    types = packages;
    usage = packages;
    webhookCheck = packages;
    withMounts = packages;
    withMountsOn = packages;

    # Cluster definitions: building a cluster, environments, Helm charts,
    # flavors, and modules.
    buildCluster = clusters;
    callPackagePhase1 = clusters;
    checkPackageOptions = clusters;
    clusterScoped = clusters;
    extractStoreHash = clusters;
    fetchHelmChart = clusters;
    flavors = clusters;
    helmChart = clusters;
    importChart = clusters;
    importChartCrds = clusters;
    kixlib = clusters;
    mergeFragments = clusters;
    mkEnv = clusters;
    mkImportScope = clusters;
    mkLocked = clusters;
    mkManifests = clusters;
    mkNamespace = clusters;
    mkResource = clusters;
    mkScope = clusters;
    modules = clusters;
    nsOf = clusters;
    packageOptionViolations = clusters;
    peekPackageMeta = clusters;
    rbac = clusters;
    resolveArg = clusters;
    rules = clusters;
  };
in
{
  # Return the set `audience` sees, taking each value from `values`.
  # `values` holds what the builder defines, and may hold names other sets
  # take from it. `own` lists the names the builder itself defines, which
  # must all appear in this file for `audience`.
  select =
    {
      audience,
      values,
      own ? values,
    }:
    let
      unknown = lib.unique (
        builtins.filter (a: !(builtins.elem a known)) (
          [ audience ] ++ lib.concatLists (builtins.attrValues audiences)
        )
      );
      unlisted = builtins.filter (n: !(audiences ? ${n})) (builtins.attrNames own);
      # Names the builder defines that this file lists only for other sets.
      # `values` may hold such names for another set to take, and `own` may
      # not, because the builder would define them for nothing.
      elsewhere = builtins.filter (n: audiences ? ${n} && !(builtins.elem audience audiences.${n})) (
        builtins.attrNames own
      );
      names = builtins.filter (n: builtins.elem audience audiences.${n}) (builtins.attrNames audiences);
    in
    if unknown != [ ] then
      throw "kix/lib/surface.nix names unknown audience(s): ${lib.concatStringsSep ", " unknown}. Valid audiences: ${lib.concatStringsSep ", " known}."
    else if unlisted != [ ] then
      throw "The `kix` set for ${audience} defines ${lib.concatStringsSep ", " unlisted}, which kix/lib/surface.nix does not list. Add each name to `audiences` in kix/lib/surface.nix, or remove it from that `kix` set."
    else if elsewhere != [ ] then
      let
        pronoun = if builtins.length elsewhere == 1 then "it" else "them";
      in
      throw "The `kix` builder for `${audience}` defines ${lib.concatStringsSep ", " elsewhere}, but `audiences` in kix/lib/surface.nix does not include `\"${audience}\"` for ${pronoun}, so `select` would drop ${pronoun}. Add `\"${audience}\"` to each entry in `audiences` in kix/lib/surface.nix, or remove ${pronoun} from that builder's `own` attributes."
    else
      lib.genAttrs names (
        n:
        values.${n}
          or (throw "kix/lib/surface.nix lists `${n}` in `audiences` for ${audience}, but that `kix` set does not define it. Define it there, or remove this audience from its entry in kix/lib/surface.nix.")
      );
}
