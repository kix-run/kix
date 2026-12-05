# Tests for the names of findings (rules/registry.nix): every scorecard
# rule, library warning, and validation check has one, and a warning record
# without a name is refused (core/error.nix).

{
  lib,
  publicKix,
  mkCluster,
  mkCmPackage,
  baseInstances,
  ...
}:

let
  errors = import ../../core/error.nix { inherit lib; };
  inherit (errors) registry;
  sourceLines = import ../source-lines.nix { inherit lib; };

  fails = v: !(builtins.tryEval (builtins.deepSeq v v)).success;

  names = map (e: e.name) registry.list;

  # Every name of the form `<group>.<word>` that `text` holds in a string,
  # for the groups whose names the library writes in its own source.
  namesIn =
    text:
    lib.concatMap (part: if builtins.isList part then [ (builtins.head part) ] else [ ]) (
      builtins.split "\"((library|podSecurity)\\.[A-Za-z0-9]+)\"" text
    );

  # The source that raises warnings: the library without its tests and
  # without the registry, and the packages, contracts, and modules.
  sourceFiles =
    builtins.filter (
      f: !(lib.hasInfix "/tests/" (toString f)) && !(lib.hasSuffix "/rules/registry.nix" (toString f))
    ) (sourceLines.nixFiles ../..)
    ++ lib.concatMap sourceLines.nixFiles [
      ../../../packages
      ../../../contracts
      ../../../modules
    ];

  namesInSource = lib.unique (lib.concatMap (f: namesIn (builtins.readFile f)) sourceFiles);

  # The names `eval/validate.nix` gives its checks.
  checkNames =
    lib.concatMap (part: if builtins.isList part then [ "validation.${builtins.head part}" ] else [ ])
      (
        builtins.split "named \"([A-Za-z0-9]+)\" [A-Za-z]+Failures" (
          builtins.readFile ../../eval/validate.nix
        )
      );

  inGroup = group: builtins.filter (lib.hasPrefix "${group}.") names;

  # The warnings of an instance of `package`, as records.
  warningsOf =
    package:
    (mkCluster [
      baseInstances
      { instances.appns.probe.package = package; }
    ]).instances.appns.probe._diagnostics.warnings;

  packageWarning = warnings: mkCmPackage { name = "main"; } // { inherit warnings; };
in
{
  # Every name is listed once, has a known class and level, and every rule
  # of `kix.rules` is listed with its own severity.
  diagnostic-names-registry-is-complete =
    let
      ruleNames = lib.concatLists (
        lib.mapAttrsToList (
          category: rules: map (rule: "${category}.${rule}") (builtins.attrNames rules)
        ) publicKix.rules
      );
      missingRules = builtins.filter (n: !(registry.entries ? ${n})) ruleNames;
      wrongLevel = builtins.filter (
        n:
        let
          parts = lib.splitString "." n;
          rule = publicKix.rules.${builtins.elemAt parts 0}.${builtins.elemAt parts 1};
        in
        registry.entries.${n}.level != (rule.severity or "warning")
        || registry.entries.${n}.class != "policy"
      ) ruleNames;
      badEntries = builtins.filter (
        e:
        !(builtins.elem e.class [
          "policy"
          "guard"
        ])
        || !(builtins.elem e.level [
          "info"
          "warning"
          "error"
        ])
        || builtins.match "[a-zA-Z]+\\.[a-zA-Z0-9]+" e.name == null
        || e.description == ""
      ) registry.list;
      guardsAreErrors = builtins.all (e: e.class != "guard" || e.level == "error") registry.list;
    in
    (
      lib.unique names == names
      && missingRules == [ ]
      && wrongLevel == [ ]
      && badEntries == [ ]
      && guardsAreErrors
      && builtins.all (n: builtins.all (t: registry.entries ? ${t}) (registry.newNames n)) (
        builtins.attrNames registry.renamed
      )
      && builtins.all (n: !(registry.entries ? ${n})) (builtins.attrNames registry.renamed)
    )
    || throw "registry: repeated=${builtins.toJSON (lib.subtractLists (lib.unique names) names)} missing=${builtins.toJSON missingRules} wrongLevel=${builtins.toJSON wrongLevel} bad=${
      builtins.toJSON (map (e: e.name) badEntries)
    }";

  # Every `library.*` and `podSecurity.*` name the source writes is in the
  # registry, and the source uses every one the registry lists.
  diagnostic-names-source-and-registry-agree =
    let
      unknown = builtins.filter (n: !(registry.entries ? ${n})) namesInSource;
      unused = lib.subtractLists namesInSource (inGroup "library" ++ inGroup "podSecurity");
    in
    (unknown == [ ] && unused == [ ])
    || throw "names the registry lacks: ${builtins.toJSON unknown}; names no code raises: ${builtins.toJSON unused}";

  # The validation checks and the registry's `validation.*` names are the
  # same set.
  diagnostic-names-reference-checks-match-registry =
    let
      listed = inGroup "validation";
    in
    (lib.sort (a: b: a < b) checkNames == lib.sort (a: b: a < b) listed && builtins.length listed == 26)
    || throw "validate.nix names ${builtins.toJSON checkNames}, the registry lists ${builtins.toJSON listed}";

  # A warning record must set `rule` to a `library.*` name in the registry.
  # The name of a scorecard rule or of a check that stops the build is
  # refused.
  diagnostic-names-warning-needs-rule =
    errors.warning null {
      rule = "library.noDnsInstance";
      message = "m";
    } == {
      rule = "library.noDnsInstance";
      message = "m";
    }
    && fails (errors.warning null { message = "m"; })
    && fails (errors.warning null "m")
    && fails (
      errors.warning null {
        rule = null;
        message = "m";
      }
    )
    &&
      builtins.all
        (
          rule:
          fails (
            errors.warning null {
              inherit rule;
              message = "m";
            }
          )
        )
        [
          "library.noSuchWarning"
          "validation.serviceAccountExists"
          "security.noPrivileged"
          "podSecurity.level"
          "scorecard.unusedAcceptance"
        ];

  # The library's own warnings must each set `rule`. One that does not
  # stops the build where the library raises it, so no default can give it
  # the name of a package's warning.
  diagnostic-names-library-warning-without-rule-fails =
    errors.ownWarnings [
      {
        rule = "library.noDnsInstance";
        message = "m";
      }
    ] == [
      {
        rule = "library.noDnsInstance";
        message = "m";
      }
    ]
    && fails (errors.ownWarnings [ "m" ])
    && fails (errors.ownWarnings [ { message = "m"; } ])
    && fails (
      errors.ownWarnings [
        {
          rule = null;
          message = "m";
        }
      ]
    );

  # An error keeps a known `rule` and shows it before the message. An
  # unknown one is left out, and the message says why and gives the nearest
  # name.
  diagnostic-names-error-shows-rule =
    let
      shown = errors.text {
        errors = [
          {
            id = "K0001";
            rule = "validation.serviceAccountExists";
            instance = "shop/db";
            message = "m";
          }
        ];
      };
      misspelt = errors.text {
        errors = [
          {
            rule = "validation.serviceAcountExists";
            message = "m";
          }
        ];
      };
    in
    (
      lib.hasPrefix "[K0001] validation.serviceAccountExists: shop/db: m\n" shown
      && lib.hasInfix "is not a known finding name" misspelt
      && lib.hasInfix "Did you mean `validation.serviceAccountExists` instead of `validation.serviceAcountExists`?" misspelt
    )
    || throw "rule in an error: ${shown} ${misspelt}";

  # Every name is `<group>.<word>` in lowerCamelCase. An earlier name in
  # `renamed` is no current name, and it maps to a current one.
  diagnostic-names-form =
    let
      malformed = builtins.filter (
        n: builtins.match "[a-z][A-Za-z0-9]*\\.[a-z][A-Za-z0-9]*" n == null
      ) registry.names;
      reused = builtins.filter (n: registry.entries ? ${n}) (builtins.attrNames registry.renamed);
      dangling = builtins.filter (n: !(registry.entries ? ${n})) (
        lib.concatMap registry.newNames (builtins.attrNames registry.renamed)
      );
    in
    (malformed == [ ] && reused == [ ] && dangling == [ ])
    || throw "names in the wrong form: ${builtins.toJSON malformed}; renamed names still in use: ${builtins.toJSON reused}; renamed targets that are no name: ${builtins.toJSON dangling}";

  # `suggest` gives the new names of a renamed rule, the nearest name for a
  # misspelt one, and nothing for a name that resembles none. It does not
  # offer new names that are not all valid where the old one was written.
  diagnostic-names-suggest =
    registry.suggest registry.names "reliability.hasResourceLimits"
    == "`reliability.hasResourceLimits` is now `reliability.hasCpuLimit` and `reliability.hasMemoryLimit`."
    &&
      registry.suggest registry.names "reliability.boundedResources"
      == "`reliability.boundedResources` is now `reliability.hasCpuRequest`, `reliability.hasMemoryRequest`, `reliability.hasCpuLimit`, and `reliability.hasMemoryLimit`."
    &&
      registry.suggest registry.names "reliability.hasLivenesProbe"
      == "Did you mean `reliability.hasLivenessProbe` instead of `reliability.hasLivenesProbe`?"
    && registry.suggest registry.names "nothing-like-a-rule" == null
    &&
      registry.suggest [ "reliability.hasLivenessProbe" ] "dependencies.optionalInOtherNamespace" == null
    && registry.suggest [ "reliability.hasLivenessProbe" ] "reliability.hasProbes" == null
    &&
      registry.suggest registry.names "dependencies.optionalInOtherNamespace"
      == "`dependencies.optionalInOtherNamespace` is now `library.optionalDependencyInOtherNamespace`.";

  # A package's warning that sets no `rule`, whether a string, a record, or
  # a record with `rule = null`, takes `library.packageWarning`. One that
  # sets a name keeps it.
  diagnostic-names-package-warning-default =
    let
      rules = map (w: w.rule) (
        warningsOf (
          packageWarning (_: [
            "a string"
            { message = "a record"; }
            {
              rule = null;
              message = "a record with a null rule";
            }
            {
              rule = "library.metricsApiUnverified";
              message = "a named record";
            }
          ])
        )
      );
    in
    rules == [
      "library.packageWarning"
      "library.packageWarning"
      "library.packageWarning"
      "library.metricsApiUnverified"
    ]
    || throw "package warning names: ${builtins.toJSON rules}";

  # A package's warning that names a rule the registry lacks, or one
  # outside the `library` group, stops the build.
  diagnostic-names-package-warning-unknown-rule-fails =
    builtins.all
      (
        rule:
        fails (
          warningsOf (
            packageWarning (_: [
              {
                inherit rule;
                message = "m";
              }
            ])
          )
        )
      )
      [
        "library.noSuchWarning"
        "validation.serviceAccountExists"
        "security.noPrivileged"
      ];

  # A warning of a cluster hook that sets no `rule` takes
  # `library.hookWarning`, and every warning of the cluster has a name.
  diagnostic-names-hook-warning-default =
    let
      cluster = mkCluster [
        baseInstances
        { hooks.clusterProcessors.probe = _: { warnings = [ "from a hook" ]; }; }
      ];
      all = cluster.diagnostics.warnings;
      fromHook = builtins.filter (w: w.message == "from a hook") all;
    in
    (
      map (w: w.rule) fromHook == [ "library.hookWarning" ]
      && builtins.all (w: registry.entries ? ${w.rule}) all
    )
    || throw "hook warning names: ${builtins.toJSON all}";
}
