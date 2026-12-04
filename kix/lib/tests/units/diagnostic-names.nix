# Tests for the names of findings (rules/registry.nix): every scorecard
# rule, library warning, and reference check has one, and a warning record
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
    lib.concatMap (part: if builtins.isList part then [ "references.${builtins.head part}" ] else [ ])
      (
        builtins.split "named \"([A-Za-z0-9]+)\" [A-Za-z]+Failures" (
          builtins.readFile ../../eval/validate.nix
        )
      );

  inGroup = group: builtins.filter (lib.hasPrefix "${group}.") names;

  # Return the lines of `file` that write a warning as a bare string: a
  # string that is an item of a `warnings` list, or the value that
  # `lib.optional` returns inside the definition of a `warnings` value. The
  # string may start on the line after `lib.optional` and its condition.
  bareStringWarnings =
    file:
    let
      lines = lib.splitString "\n" (builtins.readFile file);
      indentOf = line: builtins.stringLength (builtins.head (builtins.match "([[:space:]]*).*" line));
      starts =
        line: builtins.match "[[:space:]]*[A-Za-z_.]*[wW]arnings =.*" (sourceLines.code line) != null;
      isBare =
        line:
        let
          code = sourceLines.code line;
        in
        builtins.match ".*[wW]arnings = \\[[[:space:]]*\".*" code != null
        || builtins.match ".*lib\\.optionals? (\\([^()]*\\)|[A-Za-z0-9_.']+) \\(?\".*" code != null;
      # A definition that starts with `=` at the end of its line has its
      # value on the lines below, one level in, and ends there. Any other
      # ends on a line at the level it started.
      step =
        state: line:
        let
          n = state.n + 1;
          code = lib.trim (sourceLines.code line);
          opening = state.indent == null && starts line;
          inside = state.indent != null || opening;
          indent =
            if opening then indentOf line + (if lib.hasSuffix "=" code then 2 else 0) else state.indent;
          closes = inside && lib.hasSuffix ";" code && indentOf line <= indent;
        in
        {
          inherit n;
          indent = if closes then null else indent;
          previous = if code == "(" || code == "" then state.previous else code;
          found =
            state.found
            ++ lib.optional (
              inside
              && (
                isBare line
                || (lib.hasPrefix "\"" code && builtins.match ".*lib\\.optionals?( .*)?" state.previous != null)
              )
            ) "${toString file}:${toString n}";
        };
    in
    (builtins.foldl' step {
      n = 0;
      previous = "";
      indent = null;
      found = [ ];
    } lines).found;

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
      && builtins.all (n: registry.entries ? ${registry.renamed.${n}}) (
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

  # The reference checks and the registry's `references.*` names are the
  # same list, in the same order.
  diagnostic-names-reference-checks-match-registry =
    let
      listed = inGroup "references";
    in
    (lib.sort (a: b: a < b) checkNames == lib.sort (a: b: a < b) listed && builtins.length listed == 26)
    || throw "validate.nix names ${builtins.toJSON checkNames}, the registry lists ${builtins.toJSON listed}";

  # A warning record must set `rule` to a name in the registry.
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
        rule = "library.noSuchWarning";
        message = "m";
      }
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
            rule = "references.serviceAccount";
            instance = "shop/db";
            message = "m";
          }
        ];
      };
      misspelt = errors.text {
        errors = [
          {
            rule = "references.serviceAcount";
            message = "m";
          }
        ];
      };
    in
    (
      lib.hasPrefix "[K0001] references.serviceAccount: shop/db: m\n" shown
      && lib.hasInfix "is not the name of a finding" misspelt
      && lib.hasInfix "The nearest known name to `references.serviceAcount` is `references.serviceAccount`." misspelt
    )
    || throw "rule in an error: ${shown} ${misspelt}";

  # `suggest` gives the new name of a renamed rule, the nearest name for a
  # misspelt one, and nothing for a name that resembles none.
  diagnostic-names-suggest =
    registry.suggest registry.names "reliability.hasResourceLimits"
    == "`reliability.hasResourceLimits` is now `reliability.boundedResources`."
    &&
      registry.suggest registry.names "reliability.hasProbe"
      == "The nearest known name to `reliability.hasProbe` is `reliability.hasProbes`."
    && registry.suggest registry.names "nothing-like-a-rule" == null;

  # A package's warning that sets no `rule`, whether a string or a record,
  # takes `library.packageWarning`. One that sets a name keeps it.
  diagnostic-names-package-warning-default =
    let
      rules = map (w: w.rule) (
        warningsOf (
          packageWarning (_: [
            "a string"
            { message = "a record"; }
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
      "library.metricsApiUnverified"
    ]
    || throw "package warning names: ${builtins.toJSON rules}";

  # A package's warning that names a rule the registry lacks stops the
  # build.
  diagnostic-names-package-warning-unknown-rule-fails = fails (
    warningsOf (
      packageWarning (_: [
        {
          rule = "library.noSuchWarning";
          message = "m";
        }
      ])
    )
  );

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

  # This repository's own code gives every warning a name, so no warning in
  # the library or its packages is a bare string.
  diagnostic-names-no-bare-string-warnings =
    let
      offenders = lib.concatMap bareStringWarnings sourceFiles;
    in
    offenders == [ ]
    || throw "write the warning as a record with `rule` at: ${builtins.concatStringsSep ", " offenders}";

  # The scan above finds each form of a bare string it looks for.
  diagnostic-names-scan-finds-bare-strings =
    let
      sample = builtins.toFile "sample.nix" ''
        {
          warnings = [ "one" ];
          more.warnings =
            { config, ... }:
            lib.optional config.flag "two"
            ++ lib.optional (config.size < 5) "three"
            ++ lib.optional (config.size < 5 && config.other == "a long condition")
              "four"
            ++ lib.optional (config.size < 5 && config.other == "a long condition") (
              "five" + " and more"
            )
            ++ lib.optional config.flag {
              rule = "library.packageWarning";
              message =
                "named";
            };
          other = lib.optional config.flag "not a warning";
        }
      '';
    in
    builtins.length (bareStringWarnings sample) == 5
    || throw "scan found: ${builtins.toJSON (bareStringWarnings sample)}";
}
