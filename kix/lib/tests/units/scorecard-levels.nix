# Tests for the cluster's scorecard settings: `scorecard.levels`,
# `scorecard.exceptions`, and `scorecard.maxDefaultLevel`. They cover the
# order of precedence (`resolve` in `scorecard.nix`), the settings the build
# refuses, the levels of library warnings, and the refusal of the options
# these replaced.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  k8s,
  mkCluster,
  manifests,
  containerBase,
  publicKix,
  kixlib,
  evalFails,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  evalCaught = helpers.loadCaught ../../eval {
    inherit lib k8s;
    self = ../../../..;
  };
  scorecard = import ../../scorecard.nix { inherit lib; };
  rules = import ../../rules { inherit lib; };

  probes = "reliability.hasProbes";
  nonRoot = "security.nonRoot";
  why = "A test.";

  # A Deployment with the containers `web` and `sidecar`, which have no
  # probes and may run as root.
  web =
    {
      accept ? [ ],
      meta ? { },
      warnings ? [ ],
    }:
    {
      meta = {
        version = "test";
        owner = "app-team";
      }
      // meta;
      warnings = _: warnings;
      build =
        { self, scope, ... }:
        {
          deployment = scope.mkDeployment {
            name = "web";
            inherit accept;
            spec = {
              selector.matchLabels.app = "web";
              template.spec.containers =
                map
                  (
                    name:
                    containerBase
                    // {
                      inherit name;
                      image = "example.test/web:1";
                    }
                  )
                  [
                    "web"
                    "sidecar"
                  ];
            };
          };
          root = self.deployment;
        };
    };

  clusterWith =
    build: package: settings:
    build {
      name = "test";
      modules = [
        {
          scorecard = {
            enable = true;
          }
          // settings;
          instances.a.web = { inherit package; };
        }
      ];
    };
  clusterOf = clusterWith (args: mkCluster args.modules);
  reportOf = package: settings: (clusterOf package settings).scorecardReport;
  # The failed assertions of a cluster, as records.
  failedOf =
    package: settings:
    (clusterWith evalCaught.buildCluster package settings).diagnostics.failedAssertions;
  failed = failedOf (web { });
  textOf = a: "${a.message} ${a.fix or ""}";
  # True when the cluster's settings fail the build with an assertion whose
  # text holds every string in `needles`.
  refuses =
    needles: settings:
    let
      all = failed settings;
    in
    builtins.any (a: builtins.all (n: lib.hasInfix n (textOf a)) needles) all
    || throw "expected ${builtins.toJSON needles} in: ${builtins.toJSON (map textOf all)}";
  passes =
    settings:
    let
      own = builtins.filter (a: lib.hasPrefix "scorecard." (a.clusterOption or "")) (failed settings);
    in
    own == [ ] || throw "expected no refusal, got: ${builtins.toJSON (map textOf own)}";
  ids = settings: map (a: a.id or null) (failed settings);

  ofRule = rule: builtins.filter (f: f.rule == rule);
  levelsOf = rule: report: lib.unique (map (f: f.severity) (ofRule rule report.findings));

  level = level: {
    inherit level;
    reason = why;
  };
  exception = target: result: target // result // { reason = why; };

  # The level `resolve` gives a finding of a `warning` rule at one place.
  resolveAt =
    settings:
    scorecard.resolve {
      inherit settings;
      ruleName = "cat.r";
      rule.severity = "warning";
      target = {
        namespace = "a";
        owner = "app-team";
        instance = "a/web";
        object = "Deployment/web";
        container = "sidecar";
      };
      acceptance = {
        by = "package";
        reason = "The package's reason.";
      };
    };

  accepting = [
    {
      rule = probes;
      reason = "web v1 serves no health endpoint.";
    }
  ];
in
{
  # Each step of the order of precedence wins over the steps below it:
  # the narrowest exception, then the package's acceptance, then
  # `scorecard.levels`, then the built-in level under the cap.
  scorecard-levels-order-of-precedence =
    let
      entry =
        target: level:
        {
          rule = "cat.r";
          inherit level;
        }
        // target;
      builtIn = resolveAt { };
      capped = resolveAt { maxDefaultLevel = "info"; };
      byLevels = resolveAt {
        maxDefaultLevel = "info";
        levels."cat.r" = "error";
      };
      byException = resolveAt {
        levels."cat.r" = "error";
        exceptions = [ (entry { owner = "app-*"; } "info") ];
      };
      acceptedByCluster = resolveAt {
        exceptions = [
          (entry { namespace = "a"; } "info")
          {
            rule = "cat.*";
            instance = "a/web";
            accept = true;
            reason = why;
          }
        ];
      };
      ignored = resolveAt { levels."cat.r".honorPackageAcceptances = false; };
      # Each target wins over every target before it in this list.
      reach = [
        { owner = "app-team"; }
        { namespace = "a"; }
        { instance = "a/web"; }
        { object = "Deployment/web"; }
        { container = "sidecar"; }
      ];
      narrowerWins = lib.all (
        i:
        let
          wider = builtins.elemAt reach (i - 1);
          narrower = builtins.elemAt reach i;
          result =
            order:
            (resolveAt {
              exceptions = order [
                (entry wider "info")
                (entry narrower "error")
              ];
            }).severity;
        in
        result lib.id == "error" && result lib.reverseList == "error"
      ) (lib.range 1 4);
      elsewhere = resolveAt { exceptions = [ (entry { namespace = "b"; } "error") ]; };
      off = resolveAt { levels."cat.r" = "off"; };
      onAgain = resolveAt {
        levels."cat.r" = "off";
        exceptions = [ (entry { namespace = "a"; } "error") ];
      };
    in
    (
      builtIn.severity == "warning"
      && builtIn.defaultSeverity == "warning"
      && builtIn.accepted.by == "package"
      && capped.severity == "info"
      && byLevels.severity == "error"
      && byLevels.accepted.by == "package"
      # An exception that sets a level wins over the package's acceptance.
      && byException.severity == "info"
      && byException.accepted == null
      # An accepting exception gives the level the finding has without it.
      &&
        acceptedByCluster.accepted == {
          by = "cluster";
          reason = why;
        }
      && acceptedByCluster.severity == "info"
      && acceptedByCluster.exception == 2
      && ignored.accepted == null
      && ignored.severity == "warning"
      && narrowerWins
      && elsewhere.severity == "warning"
      && off.severity == null
      && onAgain.severity == "error"
      && onAgain.accepted == null
    )
    || throw "precedence: ${
      builtins.toJSON {
        inherit
          builtIn
          capped
          byLevels
          byException
          acceptedByCluster
          ignored
          narrowerWins
          off
          onAgain
          ;
      }
    }";

  # Two entries of equal reach that give one finding different results stop
  # the build. Two that agree, or two of different reach, do not.
  scorecard-levels-equal-entries-that-disagree-fail =
    let
      both = a: b: {
        exceptions = [
          {
            rule = "cat.*";
            namespace = "a";
            level = a;
          }
          {
            rule = "cat.r";
            namespace = "*";
            level = b;
          }
        ];
      };
      fails = settings: !(builtins.tryEval (builtins.deepSeq (resolveAt settings) true)).success;
      mixed = {
        exceptions = [
          {
            rule = "cat.r";
            namespace = "a";
            level = "info";
          }
          {
            rule = "cat.r";
            namespace = "a";
            accept = true;
            reason = why;
          }
        ];
      };
      inCluster = {
        exceptions = [
          (exception {
            rule = probes;
            namespace = "a";
          } { level = "info"; })
          (exception {
            rule = "reliability.*";
            namespace = "*";
          } { level = "off"; })
        ];
      };
    in
    (
      fails (both "info" "error")
      && !(fails (both "info" "info"))
      && (resolveAt (both "info" "info")).severity == "info"
      && fails mixed
      && evalFails (clusterOf (web { }) inCluster)
    )
    || throw "equal entries that disagree did not fail, or two that agree did";

  # A level in `scorecard.levels` applies to the whole cluster and is used
  # as written: `error` fails the build under the default cap, which lowers
  # only built-in levels.
  scorecard-levels-explicit-level-is-used-as-written =
    let
      default = reportOf (web { }) { };
      lowered = reportOf (web { }) { levels.${probes} = level "info"; };
    in
    (
      levelsOf probes default == [ "warning" ]
      # `security.nonRoot` is built in at `error`, and the cap lowers it.
      && levelsOf nonRoot default == [ "warning" ]
      && (builtins.head (ofRule nonRoot default.findings)).defaultSeverity == "error"
      && levelsOf probes lowered == [ "info" ]
      && !(evalFails (clusterOf (web { }) { }))
      && evalFails (clusterOf (web { }) { levels.${probes} = "error"; })
      && evalFails (clusterOf (web { }) { maxDefaultLevel = "error"; })
      && evalFails (
        clusterOf (web { }) {
          exceptions = [
            {
              rule = probes;
              container = "sidecar";
              level = "error";
            }
          ];
        }
      )
    )
    || throw "levels: ${builtins.toJSON default.summary} ${builtins.toJSON lowered.summary}";

  # A rule that is off reports nothing and is listed with its reason. An
  # exception can turn it on again for part of the cluster.
  scorecard-levels-off-is-listed-with-its-reason =
    let
      off = {
        levels.${probes} = level "off";
      };
      report = reportOf (web { }) off;
      partly = reportOf (web { }) (
        off
        // {
          exceptions = [
            {
              rule = probes;
              container = "sidecar";
              level = "info";
              reason = why;
            }
          ];
        }
      );
    in
    (
      ofRule probes report.findings == [ ]
      &&
        report.rulesOff == [
          {
            rule = probes;
            reason = why;
          }
        ]
      && lib.unique (map (f: f.container) (ofRule probes partly.findings)) == [ "sidecar" ]
      && levelsOf probes partly == [ "info" ]
    )
    || throw "off: ${builtins.toJSON report.rulesOff} ${builtins.toJSON (ofRule probes partly.findings)}";

  # A setting that turns a rule off or lowers its level needs a reason. A
  # setting that raises a level, or names the built-in level, needs none.
  scorecard-levels-lower-level-needs-a-reason =
    let
      lower = {
        rule = nonRoot;
        namespace = "a";
        level = "warning";
      };
    in
    refuses [ "turns `${probes}` off and gives no reason" "reason = \"...\"" ] {
      levels.${probes} = "off";
    }
    && refuses [ "sets `${probes}` to `info`, which is lower than its built-in level `warning`" ] {
      levels.${probes} = "info";
    }
    && refuses [ "sets `${nonRoot}` to `warning`" "built-in level `error`" ] {
      levels.${nonRoot}.level = "warning";
    }
    && refuses [ "gives no reason" ] {
      levels.${probes} = {
        level = "off";
        reason = "  ";
      };
    }
    &&
      refuses
        [
          "entry 1 (rule = \"${nonRoot}\"; namespace = \"a\")"
          "lower than the built-in level of `${nonRoot}`"
        ]
        {
          exceptions = [ lower ];
        }
    && refuses [ "accepts findings and gives no reason" ] {
      exceptions = [
        {
          rule = probes;
          namespace = "a";
          accept = true;
        }
      ];
    }
    && refuses [ "turns findings off and gives no reason" ] {
      exceptions = [
        {
          rule = "*";
          owner = "app-team";
          level = "off";
        }
      ];
    }
    && passes {
      levels.${probes} = "warning";
      levels."governance.hasOwner" = "error";
      levels.${nonRoot} = level "info";
      exceptions = [
        (lower // { reason = why; })
        {
          rule = probes;
          namespace = "nowhere";
          level = "error";
        }
      ];
    };

  # An entry of `scorecard.exceptions` names a target, sets a level or
  # accepts, and writes an instance and an object in their two-part form.
  scorecard-levels-malformed-exception-refused =
    refuses [ "names no target besides the rule" "scorecard.levels" ] {
      exceptions = [
        {
          rule = probes;
          level = "error";
        }
      ];
    }
    && refuses [ "sets neither `level` nor `accept = true`" ] {
      exceptions = [
        {
          rule = probes;
          namespace = "a";
        }
      ];
    }
    && refuses [ "sets both `level` and `accept = true`" ] {
      exceptions = [
        (exception
          {
            rule = probes;
            namespace = "a";
          }
          {
            level = "info";
            accept = true;
          }
        )
      ];
    }
    && refuses [ "`instance = \"web\"`" "<namespace>/<name>" ] {
      exceptions = [
        (exception {
          rule = probes;
          instance = "web";
        } { accept = true; })
      ];
    }
    && refuses [ "`object = \"web\"`" "<Kind>/<name>" ] {
      exceptions = [
        (exception {
          rule = probes;
          object = "web";
        } { accept = true; })
      ];
    }
    && refuses [ "accepts `scorecard.unusedAcceptance`, which cannot be accepted" ] {
      exceptions = [
        (exception {
          rule = "scorecard.unusedAcceptance";
          namespace = "a";
        } { accept = true; })
      ];
    }
    # A misspelt field is an error of the option's type.
    && evalFails (
      clusterOf (web { }) {
        exceptions = [
          {
            rule = probes;
            namespase = "a";
            level = "error";
          }
        ];
      }
    )
    && evalFails (clusterOf (web { }) { levels.${probes}.levle = "error"; });

  # A name that no rule and no library warning has fails with `[K7580]`, in
  # `scorecard.levels` and as a pattern in `scorecard.exceptions`. The fix
  # gives the nearest name.
  scorecard-levels-unknown-name-refused =
    let
      at = rule: {
        exceptions = [
          {
            inherit rule;
            namespace = "a";
            level = "error";
          }
        ];
      };
      known = {
        rules = rules // {
          cat.r = {
            description = "a rule that reports nothing";
            level = "manifest";
            severity = "warning";
            check = _: [ ];
          };
        };
        levels = {
          "cat.r" = "error";
          ${probes} = "error";
          "library.noDnsInstance" = "error";
          "scorecard.unusedAcceptance" = "error";
        };
        exceptions = [
          (exception {
            rule = "reliability.*";
            namespace = "a";
          } { level = "info"; })
          (exception {
            rule = "library.*";
            owner = "team-*";
          } { level = "info"; })
          (exception {
            rule = "*";
            namespace = "kube-system";
          } { level = "info"; })
        ];
      };
    in
    !(builtins.elem "K7580" (ids known))
    && builtins.elem "K7580" (ids {
      levels."reliability.noSuchRule" = "error";
    })
    && builtins.elem "K7580" (ids (at "nosuch.*"))
    &&
      refuses
        [
          "In scorecard.levels, `reliability.hasProbe` matches no rule"
          "Did you mean `${probes}` instead of `reliability.hasProbe`? "
        ]
        {
          levels."reliability.hasProbe" = "error";
        }
    && refuses [
      "In scorecard.exceptions, `library.noDnsInstanse`"
      "Did you mean `library.noDnsInstance`"
    ] (at "library.noDnsInstanse")
    && refuses [ "Fix any typo" ] { levels."nothing.likeAnyRule" = "error"; };

  # A rule's earlier name is refused in both options, and the fix gives the
  # name it has now. A pattern that matched only an earlier name is refused
  # too.
  scorecard-levels-renamed-rule-gives-the-new-name =
    let
      renames = (import ../../rules/registry.nix { inherit lib; }).renamed;
      fixOf = settings: (builtins.head (failed settings)).fix;
      wrong = lib.filterAttrs (
        old: new:
        let
          says = lib.hasPrefix "`${old}` is now `${new}`. ";
        in
        !(
          says (fixOf {
            levels.${old} = "error";
          })
          && says (fixOf {
            exceptions = [
              {
                rule = old;
                namespace = "a";
                level = "error";
              }
            ];
          })
          && !(builtins.elem "K7580" (ids {
            levels.${new} = "error";
          }))
        )
      ) renames;
    in
    (
      wrong == { }
      && builtins.length (builtins.attrNames renames) >= 14
      && builtins.elem "K7580" (ids {
        exceptions = [
          {
            rule = "architecture.unsafe*";
            namespace = "a";
            level = "error";
          }
        ];
      })
    )
    || throw "renamed rules: ${builtins.toJSON wrong}";

  # No setting changes a validation check or the Pod Security check.
  scorecard-levels-guard-refused =
    refuses [ "names `validation.serviceSelectsPods`" "No setting changes a validation check" ] {
      levels."validation.serviceSelectsPods" = level "off";
    }
    && refuses [ "names `podSecurity.level`" ] { levels."podSecurity.level" = "error"; }
    && refuses [ "scorecard.exceptions names `validation.*`" ] {
      exceptions = [
        (exception {
          rule = "validation.*";
          namespace = "a";
        } { level = "info"; })
      ];
    }
    && !(builtins.elem "K7580" (ids {
      levels."validation.serviceSelectsPods" = level "off";
    }));

  # `honorPackageAcceptances = false` returns a finding that a package's
  # `accept` entry or `meta.unsafe` grant accepted to its level, and the
  # entry is not reported as unused.
  scorecard-levels-can-ignore-package-acceptances =
    let
      ignore = rule: { levels.${rule}.honorPackageAcceptances = false; };
      byPackage = web { accept = accepting; };
      byGrant = web { meta.unsafe = [ "run-as-root" ]; };
      honored = reportOf byPackage { };
      returned = reportOf byPackage (ignore probes);
      granted = reportOf byGrant { };
      ungranted = reportOf byGrant (ignore nonRoot);
    in
    (
      ofRule probes honored.findings == [ ]
      && builtins.length (ofRule probes honored.accepted) == 4
      && builtins.length (ofRule probes returned.findings) == 4
      && returned.accepted == [ ]
      && ofRule "scorecard.unusedAcceptance" returned.findings == [ ]
      && ofRule nonRoot granted.findings == [ ]
      && builtins.length (ofRule nonRoot granted.accepted) == 2
      && builtins.length (ofRule nonRoot ungranted.findings) == 2
      && ofRule nonRoot ungranted.accepted == [ ]
    )
    || throw "honorPackageAcceptances: ${builtins.toJSON returned.summary} ${builtins.toJSON ungranted.summary}";

  # An accepting entry of `scorecard.exceptions` marks the findings it
  # matches as accepted by the cluster, down to one container. One that
  # accepts nothing is reported, and an entry that sets a level is not.
  scorecard-levels-cluster-accepts-and-reports-unused =
    let
      accept = target: exception ({ rule = probes; } // target) { accept = true; };
      report = reportOf (web { }) {
        exceptions = [
          (accept {
            instance = "a/web";
            object = "Deployment/web";
            container = "sidecar";
          })
          (accept { namespace = "elsewhere"; })
          (exception {
            rule = probes;
            namespace = "elsewhere";
          } { level = "info"; })
        ];
      };
      unused = ofRule "scorecard.unusedAcceptance" report.findings;
    in
    (
      builtins.length report.accepted == 2
      && builtins.all (
        f:
        f.container == "sidecar"
        && f.severity == "warning"
        &&
          f.accepted == {
            by = "cluster";
            reason = why;
          }
      ) report.accepted
      && report.summary.accepted == 2
      && lib.unique (map (f: f.container) (ofRule probes report.findings)) == [ "web" ]
      && builtins.length unused == 1
      && lib.hasInfix "entry 2 (rule = \"${probes}\"; namespace = \"elsewhere\")" (builtins.head unused)
      .message
      && (builtins.head unused).level == "cluster"
    )
    || throw "cluster accept: ${builtins.toJSON report.accepted} ${builtins.toJSON unused}";

  # A library warning takes the same settings as a rule. One that is off
  # leaves the build's warnings. One at `info` or accepted moves to the
  # scorecard report. One at `error` fails the build with its own text.
  scorecard-levels-apply-to-library-warnings =
    let
      package = web { warnings = [ "The web package warns." ]; };
      own = "library.packageWarning";
      cluster = clusterOf package;
      rulesOf = c: map (w: w.rule) c.diagnostics.warnings;
      default = cluster { };
      off = cluster { levels.${own} = level "off"; };
      info = cluster { levels.${own} = level "info"; };
      capped = cluster { maxDefaultLevel = "info"; };
      accepted = cluster {
        exceptions = [
          (exception {
            rule = own;
            instance = "a/web";
          } { accept = true; })
        ];
      };
      byOwner = cluster {
        exceptions = [
          (exception {
            rule = "library.*";
            owner = "app-team";
          } { level = "off"; })
        ];
      };
      elsewhere = cluster {
        exceptions = [
          (exception {
            rule = own;
            instance = "a/other";
          } { level = "off"; })
        ];
      };
      raised = failedOf package { levels.${own} = "error"; };
      disabled = cluster {
        enable = false;
        levels.${own} = level "off";
      };
      inReport = c: ofRule own (c.scorecardReport.findings ++ c.scorecardReport.accepted);
    in
    (
      builtins.elem own (rulesOf default)
      && inReport default == [ ]
      && !(builtins.elem own (rulesOf off))
      && inReport off == [ ]
      &&
        off.scorecardReport.rulesOff == [
          {
            rule = own;
            reason = why;
          }
        ]
      && !(builtins.elem own (rulesOf info))
      && map (f: f.severity) (inReport info) == [ "info" ]
      && (builtins.head (inReport info)).instance == "web"
      && (builtins.head (inReport info)).namespace == "a"
      && rulesOf capped == [ ]
      && !(builtins.elem own (rulesOf accepted))
      && map (f: f.accepted.by) (inReport accepted) == [ "cluster" ]
      && ofRule "scorecard.unusedAcceptance" accepted.scorecardReport.findings == [ ]
      && !(builtins.elem own (rulesOf byOwner))
      && builtins.elem own (rulesOf elsewhere)
      && builtins.any (
        a: (a.rule or null) == own && a.message == "The web package warns." && a.instance == "a/web"
      ) raised
      # With the scorecard off, no setting applies.
      && builtins.elem own (rulesOf disabled)
    )
    || throw "library warnings: ${builtins.toJSON (rulesOf default)} ${builtins.toJSON (inReport info)} ${builtins.toJSON raised}";

  # Each form of the two removed options fails with `[K1113]`, and the fix
  # shows the cluster's own setting in the new form.
  scorecard-levels-removed-options-refused =
    let
      id = "K1113";
      # True when the fix of the refusal holds every string in `needles`.
      rewrites =
        needles: settings:
        let
          own = builtins.filter (a: (a.id or null) == id) (failed settings);
          text = lib.concatMapStringsSep "\n" textOf own;
        in
        (own != [ ] && builtins.all (n: lib.hasInfix n text) needles)
        || throw "expected ${builtins.toJSON needles} in: ${text}";
      capNote = "Until now scorecard.maxSeverity (\"warning\", the default) lowered";
    in
    rewrites
      [
        "scorecard.levels.\"${probes}\" = { level = \"info\"; reason = \"...\"; };"
        "Replace each \"...\""
      ]
      {
        ruleOverrides.byRule.${probes}.severity = "info";
      }
    &&
      rewrites
        [
          "scorecard.levels.\"${probes}\" = \"error\";"
          "${capNote} ${probes} to `warning`"
          "Write \"warning\" there to keep the earlier result."
        ]
        {
          ruleOverrides.byRule.${probes}.severity = "error";
        }
    && rewrites [ "scorecard.levels.\"${probes}\" = { level = \"off\"; reason = \"...\"; };" ] {
      ruleOverrides.byRule.${probes}.enabled = false;
    }
    &&
      rewrites
        [
          "{ rule = \"reliability.*\"; namespace = \"preview-*\"; level = \"info\"; reason = \"...\"; }"
          "scorecard.exceptions = ["
        ]
        {
          ruleOverrides.byNamespace."preview-*"."reliability.*".severity = "info";
        }
    && rewrites [ "{ rule = \"${probes}\"; owner = \"app-team\"; level = \"error\"; }" capNote ] {
      ruleOverrides.byOwner."app-team".${probes}.severity = "error";
    }
    && rewrites [ "scorecard.maxDefaultLevel = \"error\";" "caps only the built-in level" ] {
      maxSeverity = "error";
    }
    # With the old cap at `error`, a raised level did fail the build, so
    # the note about the cap is left out. Both options are refused at once.
    && (
      let
        both = failed {
          maxSeverity = "error";
          ruleOverrides.byRule.${probes}.severity = "error";
          ruleOverrides.byNamespace.a.${nonRoot}.severity = "warning";
        };
        text = lib.concatMapStringsSep "\n" textOf both;
      in
      builtins.length (builtins.filter (a: (a.id or null) == id) both) == 2
      && !(lib.hasInfix "Until now" text)
      && lib.hasInfix "The order of precedence changed." text
      && lib.hasInfix "{ rule = \"${nonRoot}\"; namespace = \"a\"; level = \"warning\"; reason = \"...\"; }" text
      || throw "both: ${text}"
    )
    # A removed option is refused with the scorecard off too.
    && rewrites [ "scorecard.maxDefaultLevel = \"info\";" ] {
      enable = false;
      maxSeverity = "info";
    }
    && rewrites [ "Remove scorecard.ruleOverrides. Set a rule's level" ] {
      ruleOverrides.byRule.${probes}.enabled = true;
    }
    && evalFails (clusterOf (web { }) { ruleOverrides.byRule.${probes}.enabled = false; })
    && !(builtins.elem id (ids { }));

  # `kix.scorecard.effectiveSeverity` reads the new options, down to the
  # place the caller names, and refuses the earlier name of a rule.
  scorecard-levels-effective-severity-reads-the-settings =
    let
      severityOf =
        scorecard: args:
        kixlib.scorecard.effectiveSeverity (
          {
            rule = nonRoot;
            namespaceName = "a";
            clusterConfig.scorecard = {
              enable = true;
              rules = publicKix.rules;
            }
            // scorecard;
          }
          // args
        );
      exceptions = [
        {
          rule = nonRoot;
          instance = "a/web";
          container = "init";
          level = "warning";
          reason = why;
        }
      ];
      old = builtins.tryEval (severityOf { } { rule = "reliability.gracefulShutdown"; });
    in
    (
      severityOf { } { } == "error"
      && severityOf { maxDefaultLevel = "warning"; } { } == "warning"
      && severityOf { levels.${nonRoot} = level "off"; } { } == null
      && severityOf { enable = false; } { } == null
      && severityOf { inherit exceptions; } { } == "error"
      &&
        severityOf { inherit exceptions; } {
          instanceName = "web";
          container = "init";
        } == "warning"
      && !old.success
      && severityOf { } { rule = "reliability.hasTerminationGracePeriod"; } == "info"
    )
    || throw "effectiveSeverity: ${builtins.toJSON old}";

  # A cluster with default settings needs none of the above, and the
  # manifests do not depend on the settings.
  scorecard-levels-leave-the-manifests-alone =
    manifests (clusterOf (web { }) { }) == manifests (
      clusterOf (web { }) {
        levels.${probes} = level "off";
        exceptions = [
          (exception {
            rule = nonRoot;
            namespace = "a";
          } { level = "info"; })
        ];
      }
    );
}
