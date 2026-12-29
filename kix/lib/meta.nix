# Read and check package metadata: `peekPackageMeta`, `servesCluster`, the
# dependency aliases, `instanceVersion`, and the static `meta` checks. It also
# turns assertions and warnings into error records:
# `evaluatePackageDiagnostics` and `combineDiagnostics` per instance, and
# `collectClusterDiagnostics`, which raises every failed assertion of the
# cluster in one error.

{ lib }:

let
  roles = import ./eval/roles.nix { inherit lib; };

  versions = import ./core/version.nix { inherit lib; };
  errors = import ./core/error.nix { inherit lib; };
  registry = import ./rules/registry.nix { inherit lib; };
  packageLib = import ./core/package.nix { inherit lib; };
  packageWarnings = import ./core/package-warnings.nix { inherit lib; };
  inherit (import ./core/util.nix { inherit lib; }) instanceLabel reasonSentence;
  inherit (import ./core/availability.nix { inherit lib; }) isReason;

  failedAssertion = message: {
    assertion = false;
    inherit message;
  };

  # Check `version` against a `minVersion`/`maxVersion` constraint set.
  # Non-version constraints fail as author errors. Null, non-version, or
  # under-precise versions emit warnings instead, except that null is skipped
  # silently when `warnWhenNull` is false. `dependency` names the dependency
  # whose version this is, or is null.
  constraintDiagnostics =
    {
      field,
      subject,
      version,
      constraint,
      describeFailure,
      warnWhenNull ? true,
      dependency ? null,
    }:
    let
      skipped = message: {
        rule = "library.versionCheckSkipped";
        inherit message dependency;
      };
      bounds = builtins.filter (b: constraint ? ${b}) [
        "minVersion"
        "maxVersion"
      ];
      badBounds = builtins.filter (b: !(versions.isVersion constraint.${b})) bounds;
      reason = lib.optionalString (constraint ? reason) ". ${constraint.reason}";
      check =
        bound:
        let
          want = constraint.${bound};
          result =
            if bound == "minVersion" then versions.atLeast version want else versions.atMost version want;
        in
        if result == null then
          {
            warnings = [
              (skipped "cannot check ${field}: ${subject} reports version \"${version}\", which is less precise than ${bound} \"${want}\", so Kix skipped this version check.")
            ];
            assertions = [ ];
          }
        else
          {
            warnings = [ ];
            assertions = lib.optional (!result) (failedAssertion (describeFailure bound want + reason));
          };
      checks = map check bounds;
    in
    if badBounds != [ ] then
      {
        warnings = [ ];
        assertions = map (
          b:
          failedAssertion "${field}.${b} ${
            builtins.toJSON constraint.${b}
          } is not a version: expected numbers separated by dots, for example \"1.31\" or \"v2.12.2\"."
        ) badBounds;
      }
    else if bounds == [ ] then
      noDiagnostics
    else if version == null && !warnWhenNull then
      noDiagnostics
    else if version == null then
      {
        warnings = [
          (skipped "cannot check ${field}: ${subject} reports no version, so Kix skipped this version check.")
        ];
        assertions = [ ];
      }
    else if !(versions.isVersion version) then
      {
        warnings = [
          (skipped "cannot check ${field}: ${subject} reports ${builtins.toJSON version}, which is not a version number (such as \"1.31\" or \"2.4.0\"), so Kix skipped this version check.")
        ];
        assertions = [ ];
      }
    else
      {
        warnings = builtins.concatMap (c: c.warnings) checks;
        assertions = builtins.concatMap (c: c.assertions) checks;
      };

  # Return warning or assertion `w` with `dependency` set to `name` unless it
  # sets one.
  aboutDependency =
    name: w:
    {
      dependency = name;
    }
    // (if builtins.isString w then { message = w; } else w);

  noDiagnostics = {
    warnings = [ ];
    assertions = [ ];
    failedAssertions = [ ];
  };

in
rec {
  peekPackageMeta =
    { package, kixlib }:
    packageLib.metaOf {
      inherit package;
      kix = kixlib;
    };

  scopeValues = [
    "cluster"
    "namespace"
  ];

  # Return `meta.scope` as declared, or null when the package leaves it
  # unset or sets a value outside `scopeValues`. `checkMetaStatic` refuses
  # such a value for every instance of the package.
  scopeOf =
    packageMeta:
    let
      scope = packageMeta.scope or null;
    in
    if builtins.elem scope scopeValues then scope else null;

  # Return whether a package serves every namespace. Dependency resolution
  # binds an instance of such a package from any namespace, and
  # auto-instantiation places it once per cluster. A package serves the whole
  # cluster when it sets `meta.scope = "cluster"`, claims a role in
  # `meta.roles`, or sets `meta.onePerCluster`. `meta.scope = "namespace"`
  # wins over `onePerCluster`, and role lookup refuses it together with a
  # role. A package that sets none of these is used from another namespace
  # only when the cluster definition names it with `ref`.
  servesCluster =
    packageMeta:
    let
      scope = scopeOf packageMeta;
    in
    scope == "cluster"
    || (
      scope != "namespace"
      && (
        (packageMeta.roles or [ ]) != [ ]
        || (packageMeta.onePerCluster or null) != null
        # `checkMetaStatic` refuses this key. Without this line, a consumer in
        # another namespace fails first, and its error hides the cause.
        || packageMeta ? conflictsWith
      )
    );

  # Return the DI aliases for an instance. Role names always remain active.
  # A list in `instanceAliases` replaces `meta.defaultAliases`, even an empty
  # one, and null keeps the defaults.
  effectiveAliases =
    { instanceAliases, packageMeta }:
    lib.unique (
      (packageMeta.roles or [ ])
      ++ (if instanceAliases != null then instanceAliases else packageMeta.defaultAliases or [ ])
    );

  # Return the aliases auto-instantiation gives an `availablePackages`
  # entry, whose package's metadata is `packageMeta`.
  availableEntryAliases =
    {
      availEntry,
      packageMeta,
      context ? "availablePackages entry",
    }:
    let
      explicitAliases = availEntry.aliases or [ ];
      # Validate `meta.roles` here because `availablePackages` entries bypass
      # `buildRolesIndex` until instantiated.
      catalogRoles = map (roles.assertKnownRole "meta.roles of ${context}") (packageMeta.roles or [ ]);
    in
    lib.unique (explicitAliases ++ catalogRoles ++ (packageMeta.defaultAliases or [ ]));

  # Return the version an instance reports on its PackageInstance and to the
  # `meta.compatibleWith` checks of its consumers. The instance's `version`
  # option wins. Next comes the `out.version` the package builds, which may
  # be null when the instance runs an image whose tag names no version.
  # A package that builds no `out.version` reports its `meta.version`.
  instanceVersion =
    {
      instCfg,
      packageOut,
      packageMeta,
    }:
    if (instCfg.version or null) != null then
      instCfg.version
    else if packageOut ? version then
      packageOut.version
    else
      packageMeta.version or null;

  checkMetaStatic =
    {
      packageMeta,
      instanceName,
      namespaceName,
      clusterConfig,
      resolvedDepMeta,
      resolutionIndex,
    }:
    let
      # `meta.k8s` holds two ranges. The bounds at its top level refuse a
      # cluster, so each needs evidence that the package fails outside it.
      # `supported` is what upstream states it supports, and only warns.
      k8s = removeAttrs (packageMeta.k8s or { }) [ "supported" ];
      k8sSupported = removeAttrs ((packageMeta.k8s or { }).supported or { }) [ "source" ];
      clusterK8s = clusterConfig.k8sVersion or null;

      supportedRange =
        let
          min = k8sSupported.minVersion or null;
          max = k8sSupported.maxVersion or null;
        in
        if min != null && max != null then
          (if min == max then "${min} only" else "${min} to ${max}")
        else if min != null then
          "${min} and later"
        else
          "${max} and earlier";
      supportedSource = (packageMeta.k8s or { }).supported.source or null;
      supportedDiag = constraintDiagnostics {
        field = "meta.k8s.supported";
        subject = "the cluster's k8sVersion";
        version = clusterK8s;
        constraint = k8sSupported;
        warnWhenNull = false;
        describeFailure =
          _: _:
          "the cluster sets k8sVersion to ${clusterK8s}, while the upstream project supports or tests Kubernetes ${supportedRange}. Kix knows of no failure on Kubernetes ${clusterK8s}, so the build continues."
          + lib.optionalString (supportedSource != null) " Source: ${supportedSource}."
          + " To stay on a supported Kubernetes version, move the cluster to one and update k8sVersion.";
      };
      supportedIsMalformed = builtins.any (
        b: k8sSupported ? ${b} && !(versions.isVersion k8sSupported.${b})
      ) (builtins.attrNames k8sSupported);
      # A version outside `supported` warns once, even when it misses both
      # bounds. A bound that is not a version stays an author error.
      supportedWarnings =
        supportedDiag.warnings
        ++ lib.optionals (!supportedIsMalformed) (
          map (message: {
            rule = "library.k8sVersionOutsideSupported";
            inherit message;
          }) (lib.unique (map (a: a.message) supportedDiag.assertions))
        );
      supportedAssertions = lib.optionals supportedIsMalformed supportedDiag.assertions;

      # Most clusters leave k8sVersion unset, so null does not warn.
      k8sDiag = constraintDiagnostics {
        field = "meta.k8s";
        subject = "the cluster's k8sVersion";
        version = clusterK8s;
        constraint = k8s;
        warnWhenNull = false;
        describeFailure =
          bound: want:
          if bound == "minVersion" then
            "package requires Kubernetes ${want} or newer, cluster targets ${clusterK8s}"
          else
            "package requires Kubernetes ${want} or older, cluster targets ${clusterK8s}";
      };

      compat = packageMeta.compatibleWith or { };
      compatDiags = builtins.concatMap (
        depName:
        map (
          depTarget:
          let
            dep = depTarget.instance;
            depVersion = dep._meta.version;
          in
          constraintDiagnostics {
            field = "meta.compatibleWith.${depName}";
            subject = "dependency '${depName}'";
            dependency = depName;
            version = depVersion;
            constraint = compat.${depName};
            describeFailure =
              bound: want:
              if bound == "minVersion" then
                "dependency '${depName}' version ${depVersion} is older than the required minimum ${want}"
              else
                "dependency '${depName}' version ${depVersion} is newer than the supported maximum ${want}";
          }
        ) (resolvedDepMeta.${depName}.targets or [ ])
      ) (builtins.attrNames compat);

      versionDiags = [ k8sDiag ] ++ compatDiags;

      onePerCluster = packageMeta.onePerCluster or null;
      defaultAliases = packageMeta.defaultAliases or [ ];
      # The other instances of the package. An import or a fork that answers
      # to the package's name counts too.
      others =
        let
          alias = builtins.head defaultAliases;
          candidates =
            (resolutionIndex.byKey.${alias} or [ ]) ++ (resolutionIndex.byDefaultAlias.${alias} or [ ]);
          byInstance = builtins.groupBy (c: "${c.namespace}/${c.instName}") candidates;
        in
        map builtins.head (
          builtins.attrValues (removeAttrs byInstance [ "${namespaceName}/${instanceName}" ])
        );
      autoInstantiatedFor = c: c.meta.autoInstantiatedFor or null;
      onePerClusterAssertions =
        if onePerCluster == null then
          [ ]
        else if !(isReason onePerCluster) then
          [
            {
              assertion = false;
              message = "`meta.onePerCluster` must be a sentence that says why a cluster can run only one instance, got ${builtins.toJSON onePerCluster}.";
              fix = "Write the reason, such as `onePerCluster = \"The operator watches every namespace, so two would change the same objects.\";`.";
            }
          ]
        else if defaultAliases == [ ] then
          [
            {
              assertion = false;
              message = "The package sets `meta.onePerCluster` and has no `meta.defaultAliases`, by which Kix finds its other instances.";
              fix = "Add `defaultAliases = [ \"<name>\" ];` to `meta`, with the argument name that other packages use for this one.";
            }
          ]
        else
          lib.optional (others != [ ]) {
            assertion = false;
            message =
              "A cluster can run only one instance of this package, and this cluster also has ${
                builtins.concatStringsSep ", " (
                  map (c: instanceLabel "${c.namespace}/${c.instName}" (autoInstantiatedFor c)) others
                )
              }. ${reasonSentence onePerCluster}"
              + lib.optionalString (builtins.any (c: autoInstantiatedFor c != null) others) (
                " Kix added the auto-instantiated one because no declared instance answers '${builtins.head defaultAliases}'. "
                + "Make ${namespaceName}/${instanceName} answer it (instances.${namespaceName}.${instanceName}.aliases), "
                + "or bind the consumers to it with deps.<arg> = ref.${namespaceName}.${instanceName}."
              );
            fix = "Keep one of these instances and remove the others.";
          };

      # Validate `meta.scope` up front, because resolution reads it only for
      # a dependency from another namespace.
      scopeValue = packageMeta.scope or null;
      scopeAssertions = lib.optional (scopeValue != null && !(builtins.elem scopeValue scopeValues)) ({
        assertion = false;
        message = "`meta.scope` is ${builtins.toJSON scopeValue}, which is not a valid package scope (`\"cluster\"` or `\"namespace\"`).";
        fix = "Set `meta.scope` to `\"cluster\"` or `\"namespace\"`, or omit `meta.scope`.";
      });

      # Refuse the keys a package once used to grant itself risk. The
      # cluster approves risk now, on the instance.
      removedKeyAssertions = map (a: a // { id = "K5880"; }) (
        lib.optional (packageMeta ? unsafe) (
          failedAssertion "`meta.unsafe` was removed. Remove `meta.unsafe` from `meta`. Kix inspects rendered pods and RBAC resources directly, and the cluster approves privileged settings or `clusterAdmin` in `instances.<namespace>.<name>.approve` (or accepts `security.nonRoot` in `scorecard.exceptions`). Document reasons with `needs` on the resource builder (or `scope.createdPods` for pods created at runtime), and replace inline PersistentVolumeClaims with a `storage` dependency."
        )
        ++ lib.optional (packageMeta ? podSecurity) (
          failedAssertion "`meta.podSecurity` was removed. Remove `meta.podSecurity` from `meta`. Kix now derives each namespace's Pod Security level from `cluster.podSecurity` and the `instances.<namespace>.<name>.approve` entries of active instances in that namespace (or uses `namespaces.<name>.podSecurity` when set)."
        )
      );

      conflictsWithAssertions = lib.optional (packageMeta ? conflictsWith) {
        assertion = false;
        id = "K8891";
        message = "`meta.conflictsWith` was removed.";
        fix = "If a cluster can run only one instance of the package, write `onePerCluster = \"<reason>\";` in `meta` instead. If two instances must not manage the same thing, such as one database user, call `scope.claim` in `build`.";
      };

      # Refuse a `meta.warnings` entry or a `meta.name` in the wrong form.
      warningNameAssertions = map (
        problem: { assertion = false; } // problem
      ) (packageWarnings.declarationsOf packageMeta).problems;

      deprecated = packageMeta.deprecated or null;
      deprecationWarnings =
        if deprecated == null then
          [ ]
        else
          [
            {
              rule = "library.packageDeprecated";
              message =
                "package '${instanceName}' is deprecated: ${deprecated.message or "no reason given"}"
                + lib.optionalString (deprecated ? replacement) ". Use '${deprecated.replacement}' instead";
            }
          ];
    in
    {
      assertions = lib.concatLists [
        (builtins.concatMap (d: d.assertions) versionDiags)
        supportedAssertions
        onePerClusterAssertions
        conflictsWithAssertions
        scopeAssertions
        removedKeyAssertions
        warningNameAssertions
      ];
      warnings =
        deprecationWarnings ++ builtins.concatMap (d: d.warnings) versionDiags ++ supportedWarnings;
    };

  evaluatePackageDiagnostics =
    {
      raw,
      evaluatedConfig,
      parts,
      depsEnrichment ? { },
      resolvedDeps ? { },
      clusterConfig ? { },
      # The package's `meta`, which declares its warning names, and
      # `{ instance; package; }` for the error that refuses an undeclared
      # one.
      packageMeta ? { },
      where ? {
        instance = null;
      },
    }:
    let
      ctx = {
        config = evaluatedConfig;
        self = parts;
        # Every bound dependency: a resolved instance, or a plain value
        # given in `deps`.
        deps = resolvedDeps;
        inherit clusterConfig;
      };

      # Name each warning the package returns. A `deps.<name>.warnings`
      # function belongs to this package too, so its warnings take this
      # package's names.
      ownWarning = packageWarnings.namer where packageMeta;

      depDiagnostics =
        lib.foldlAttrs
          (
            acc: depName: enrichment:
            let
              dep = resolvedDeps.${depName} or null;
              # The package's own assertions read an `out` that meets the
              # contract, so a broken contract is reported alone.
              broken = lib.optionals (enrichment ? contract) (
                builtins.filter (a: !a.assertion) (enrichment.contract.assertions dep)
              );
            in
            if dep == null then
              acc
            else
              {
                warnings =
                  acc.warnings
                  ++ map (w: ownWarning (aboutDependency depName w)) (
                    if enrichment ? warnings then enrichment.warnings dep else [ ]
                  );
                assertions =
                  acc.assertions
                  ++ map (aboutDependency depName) (
                    if broken != [ ] then
                      broken
                    else
                      lib.optionals (enrichment ? assertions) (enrichment.assertions dep)
                  );
              }
          )
          {
            warnings = [ ];
            assertions = [ ];
          }
          depsEnrichment;
    in
    {
      warnings =
        map ownWarning (if raw ? warnings then raw.warnings ctx else [ ]) ++ depDiagnostics.warnings;
      assertions = (if raw ? assertions then raw.assertions ctx else [ ]) ++ depDiagnostics.assertions;
    };

  # An assertion is `{ assertion; message; fix ? null; id ? null; option ?
  # null; }`, with the fields `kix.fail` takes (`core/error.nix`). A warning
  # is a record with those fields, and `rule` holds its name. Each assertion and warning
  # gets `instance` set to the instance that raised it, and `package` to the
  # id of its package when it has one, so the code that raises one leaves
  # both out of its text.
  #
  # `evaluateWarnings` computes every warning and prints nothing. The
  # instance forces it, so an error raised while a warning is worked out
  # stops the build of the instance.
  combineDiagnostics =
    {
      instanceName,
      namespaceName,
      packageId ? null,
      metaResult,
      packageResult,
      structuralWarnings,
      # The `meta` of the instance's package, whose declared warning names
      # are the only `package.*` names a warning of the instance may hold.
      packageMeta ? { },
    }:
    let
      where = {
        instance = "${namespaceName}/${instanceName}";
        package = packageId;
      };
      declared = (packageWarnings.declarationsOf packageMeta).names;
      allWarnings = map (errors.warningFor (
        where
        // {
          packageWarnings = declared;
          ruleProblem = registry.ruleProblem declared;
        }
      )) (metaResult.warnings ++ structuralWarnings ++ packageResult.warnings);
      allAssertions = map (a: lib.filterAttrs (_: v: v != null) where // a) (
        metaResult.assertions ++ packageResult.assertions
      );
      failedAssertions = builtins.filter (a: !a.assertion) allAssertions;
    in
    {
      inherit allWarnings allAssertions failedAssertions;
      evaluateWarnings = builtins.deepSeq (map (errors.describe "  ") allWarnings) null;
    };

  # Aggregate diagnostics across all instances and attach cluster- and
  # namespace-level ones. Each instance has already computed its own
  # warnings.
  collectClusterDiagnostics =
    {
      clusterName,
      allInstancesList,
      extraAssertions ? [ ],
      # The names outside the registry of findings that an error's `rule`
      # may hold, as an attribute set: the warnings the cluster's packages
      # declare, by full name, and the cluster's own scorecard rules.
      ruleNames ? { },
    }:
    let
      collect =
        field: builtins.concatMap (inst: (inst._diagnostics or noDiagnostics).${field}) allInstancesList;
      warnings = collect "warnings";
      assertions = collect "assertions" ++ extraAssertions;
      failedAssertions = collect "failedAssertions" ++ builtins.filter (a: !a.assertion) extraAssertions;
      assertionCheck =
        if failedAssertions == [ ] then
          null
        else
          errors.failAll {
            cluster = clusterName;
            ruleProblem = registry.ruleProblem ruleNames;
            errors = map (errors.fromAssertion null) failedAssertions;
          };
    in
    {
      inherit
        warnings
        assertions
        failedAssertions
        assertionCheck
        ;
    };
}
