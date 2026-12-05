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

  probes = "reliability.hasLivenessProbe";
  nonRoot = "security.nonRoot";
  why = "A test.";

  # A Deployment with the containers `web` and `sidecar`, which have a
  # readiness probe, no liveness probe, and may run as root.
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
                      readinessProbe.exec.command = [ "true" ];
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

  # The id of the refusal of `scorecard.ruleOverrides` and
  # `scorecard.maxSeverity`.
  removedId = "K1113";
  # The text of that refusal for a cluster with `settings`.
  rewriteText =
    package: settings:
    lib.concatMapStringsSep "\n" textOf (
      builtins.filter (a: (a.id or null) == removedId) (failedOf package settings)
    );
  # True when the refusal holds every string in `needles`.
  rewrites =
    needles: settings:
    let
      text = rewriteText (web { }) settings;
    in
    (text != "" && builtins.all (n: lib.hasInfix n text) needles)
    || throw "expected ${builtins.toJSON needles} in: ${text}";
  # The settings that the refusal prints, read back as Nix. The refusal
  # indents them, and nothing else in it.
  pasted =
    package: settings:
    let
      lines = builtins.filter (lib.hasPrefix "  ") (lib.splitString "\n" (rewriteText package settings));
    in
    (import (builtins.toFile "rewritten-settings.nix" "{\n${lib.concatStringsSep "\n" lines}\n}"))
    .scorecard;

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
      && acceptedByCluster.exceptions == [ 2 ]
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
  # the build, unless one names the rule exactly and the other by pattern.
  # Two that agree, or two of different reach, do not stop it.
  scorecard-levels-equal-entries-that-disagree-fail =
    let
      pair = first: second: {
        exceptions = [
          (
            {
              namespace = "a";
            }
            // first
          )
          (
            {
              namespace = "*";
            }
            // second
          )
        ];
      };
      at = rule: level: { inherit rule level; };
      fails = settings: !(builtins.tryEval (builtins.deepSeq (resolveAt settings) true)).success;
      levelOf = settings: (resolveAt settings).severity;
      accepts = {
        rule = "cat.r";
        accept = true;
        reason = why;
      };
      inCluster = pair (at "reliability.*" "info") (at "rel*" "error");
    in
    (
      fails (pair (at "cat.*" "info") (at "c*" "error"))
      && fails (pair (at "cat.r" "info") (at "cat.r" "error"))
      && !(fails (pair (at "cat.*" "info") (at "c*" "info")))
      && levelOf (pair (at "cat.*" "info") (at "c*" "info")) == "info"
      && fails (pair (at "cat.r" "info") accepts)
      && evalFails (clusterOf (web { }) inCluster)
    )
    || throw "equal entries that disagree did not fail, or two that agree did";

  # At equal reach, an entry that names the rule exactly wins over one that
  # names it by pattern, whichever comes first in the list. That makes
  # "everything in this namespace is `info`, except one rule" writable.
  scorecard-levels-exact-name-wins-over-a-pattern =
    let
      everything = exception {
        rule = "*";
        namespace = "a";
      } { level = "info"; };
      except = {
        rule = nonRoot;
        namespace = "a";
        level = "error";
      };
      pattern = {
        rule = "cat.*";
        namespace = "a";
        level = "info";
      };
      exact = {
        rule = "cat.r";
        namespace = "a*";
        level = "error";
      };
      accepts = {
        rule = "cat.*";
        namespace = "a";
        accept = true;
        reason = why;
      };
      result = entries: resolveAt { exceptions = entries; };
      report = reportOf (web { }) {
        exceptions = [
          everything
          (
            except
            // {
              level = "warning";
              reason = why;
            }
          )
        ];
      };
    in
    (
      (result [
        pattern
        exact
      ]).severity == "error"
      &&
        (result [
          exact
          pattern
        ]).severity == "error"
      # The exact entry sets a level, so the pattern does not accept.
      &&
        (result [
          accepts
          exact
        ]).accepted == null
      # A narrower pattern still wins over a wider exact name.
      &&
        (result [
          exact
          (pattern // { container = "sidecar"; })
        ]).severity == "info"
      && levelsOf probes report == [ "info" ]
      && levelsOf nonRoot report == [ "warning" ]
      && evalFails (
        clusterOf (web { }) {
          exceptions = [
            everything
            except
          ];
        }
      )
    )
    || throw "exact name against pattern: ${builtins.toJSON report.summary}";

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
    refuses [ "sets `${probes}` to `off` without a non-empty `reason`" "reason = \"...\"" ] {
      levels.${probes} = "off";
    }
    && refuses [ "lowers `${probes}` from its built-in level `warning` to `info`" ] {
      levels.${probes} = "info";
    }
    && refuses [ "lowers `${nonRoot}` from its built-in level `error` to `warning`" ] {
      levels.${nonRoot}.level = "warning";
    }
    && refuses [ "without a non-empty `reason`" ] {
      levels.${probes} = {
        level = "off";
        reason = "  ";
      };
    }
    &&
      refuses
        [
          "entry 1 (rule = \"${nonRoot}\"; namespace = \"a\")"
          "lowers `${nonRoot}` to `warning` without a non-empty `reason`"
        ]
        {
          exceptions = [ lower ];
        }
    && refuses [ "sets `accept = true` without a non-empty `reason`" ] {
      exceptions = [
        {
          rule = probes;
          namespace = "a";
          accept = true;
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
    refuses [ "must set at least one target field" "scorecard.levels" ] {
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
    # An entry cannot turn findings off, because nothing would record what
    # it hides. The fix gives the same entry as an acceptance.
    &&
      refuses
        [
          "sets `level = \"off\"`"
          "{ rule = \"${probes}\"; namespace = \"a\"; accept = true; reason = \"...\"; }"
        ]
        {
          exceptions = [
            (exception {
              rule = probes;
              namespace = "a";
            } { level = "off"; })
          ];
        }
    &&
      refuses
        [
          "uses a `*` wildcard in `container`"
          "Only `rule`, `namespace`, and `owner` support `*` wildcards"
        ]
        {
          exceptions = [
            (exception {
              rule = probes;
              container = "side*";
            } { accept = true; })
          ];
        }
    && refuses [ "cannot use the wildcard pattern `reliability.*`" "scorecard.exceptions" ] {
      levels."reliability.*" = "error";
    }
    # The cluster may accept a rule that a package may not, but not the
    # report of an unused acceptance.
    && passes {
      exceptions = [
        (exception {
          rule = "architecture.noUnsafeGrants";
          namespace = "a";
        } { accept = true; })
      ];
    }
    # The settings are checked with the scorecard off too.
    && refuses [ "In scorecard.levels, `reliability.hasProbe` matches no rule" ] {
      enable = false;
      levels."reliability.hasProbe" = "error";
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
          "In scorecard.levels, `reliability.hasLivenesProbe` matches no rule"
          "Did you mean `${probes}` instead of `reliability.hasLivenesProbe`? "
        ]
        {
          levels."reliability.hasLivenesProbe" = "error";
        }
    && refuses [
      "In scorecard.exceptions entry 1 (rule = \"library.noDnsInstanse\"; namespace = \"a\"), `library.noDnsInstanse`"
      "Did you mean `library.noDnsInstance`"
    ] (at "library.noDnsInstanse")
    && refuses [ "Fix any typo" ] { levels."nothing.likeAnyRule" = "error"; };

  # A rule's earlier name is refused in both options, and the fix gives the
  # names it has now. A name that several rules replaced is refused with the
  # id of that change. A pattern that matched only an earlier name is refused
  # too.
  scorecard-levels-renamed-rule-gives-the-new-name =
    let
      registry = import ../../rules/registry.nix { inherit lib; };
      renames = registry.renamed;
      refusalOf = settings: builtins.head (failed settings);
      wrong = lib.filterAttrs (
        old: _:
        let
          says =
            refusal:
            lib.hasPrefix "${registry.renamedSentence old} " refusal.fix
            && refusal.id == (if registry.isSplit old then "K1272" else "K7580");
        in
        !(
          says (refusalOf {
            levels.${old} = "error";
          })
          && says (refusalOf {
            exceptions = [
              {
                rule = old;
                namespace = "a";
                level = "error";
              }
            ];
          })
          && builtins.all (
            new:
            lib.intersectLists [ "K7580" "K1272" ] (ids {
              levels.${new} = "error";
            }) == [ ]
          ) (registry.newNames old)
        )
      ) renames;
    in
    (
      wrong == { }
      && builtins.length (builtins.attrNames renames) >= 16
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
    refuses
      [
        "cannot configure `validation.serviceSelectsPods`"
        "Validation checks (`validation.*`) and Pod Security checks (`podSecurity.*`) cannot be lowered, turned off, or accepted, and no setting changes them"
      ]
      {
        levels."validation.serviceSelectsPods" = level "off";
      }
    && refuses [ "cannot configure `podSecurity.level`" ] { levels."podSecurity.level" = "error"; }
    && refuses [ "scorecard.exceptions cannot configure `validation.*`" ] {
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
      && builtins.length (ofRule probes honored.accepted) == 2
      && builtins.length (ofRule probes returned.findings) == 2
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
  # matches no finding is reported, and an entry that sets a level is not.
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
      builtins.length report.accepted == 1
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
      && report.summary.accepted == 1
      && lib.unique (map (f: f.container) (ofRule probes report.findings)) == [ "web" ]
      && builtins.length unused == 1
      && lib.hasInfix "entry 2 (rule = \"${probes}\"; namespace = \"elsewhere\")" (builtins.head unused)
      .message
      && (builtins.head unused).level == "cluster"
      && !(builtins.any (f: f ? exceptions) (report.findings ++ report.accepted))
    )
    || throw "cluster accept: ${builtins.toJSON report.accepted} ${builtins.toJSON unused}";

  # An accepting entry is used when it matches a finding, whichever entry
  # won for that finding, so the order of the list does not decide which
  # entry is reported as unused. Of two entries of equal reach that accept,
  # the first gives the reason.
  scorecard-levels-unused-entry-does-not-depend-on-order =
    let
      accept =
        reason: target:
        {
          rule = probes;
          accept = true;
          inherit reason;
        }
        // target;
      first = accept "The first reason." { namespace = "a"; };
      second = accept "The second reason." { namespace = "a*"; };
      narrow = accept "The narrow reason." { container = "sidecar"; };
      nowhere = accept "No finding is here." { namespace = "elsewhere"; };
      # A narrower entry that sets a level takes every finding from `first`.
      taken = {
        rule = probes;
        instance = "a/web";
        level = "error";
      };
      reportFor =
        entries: (clusterWith evalCaught.buildCluster (web { }) { exceptions = entries; }).scorecardReport;
      unusedIn =
        entries: map (f: f.message) (ofRule "scorecard.unusedAcceptance" (reportFor entries).findings);
      reasonsIn = entries: lib.unique (map (f: f.accepted.reason) (reportFor entries).accepted);
      bothOrders = check: entries: check entries && check (lib.reverseList entries);
      noneUnused = bothOrders (entries: unusedIn entries == [ ]);
    in
    (
      noneUnused [
        first
        second
      ]
      && noneUnused [
        first
        narrow
      ]
      && noneUnused [
        first
        taken
      ]
      && bothOrders (entries: builtins.length (unusedIn entries) == 1) [
        first
        nowhere
      ]
      && lib.hasInfix "namespace = \"elsewhere\"" (
        builtins.head (unusedIn [
          nowhere
          first
        ])
      )
      &&
        reasonsIn [
          first
          second
        ] == [ "The first reason." ]
      &&
        reasonsIn [
          second
          first
        ] == [ "The second reason." ]
      &&
        lib.sort builtins.lessThan (reasonsIn [
          first
          narrow
        ]) == [
          "The first reason."
          "The narrow reason."
        ]
    )
    || throw "unused entries: ${
      builtins.toJSON (unusedIn [
        first
        second
      ])
    }";

  # An entry of `scorecard.exceptions` that sets a level applies to a
  # finding that a `meta.unsafe` grant covers, as it does to one a package
  # accepts. A narrower accepting entry keeps the finding accepted.
  scorecard-levels-exception-wins-over-a-grant =
    let
      granted = web { meta.unsafe = [ "run-as-root" ]; };
      lowered = exception {
        rule = "security.*";
        namespace = "a";
      } { level = "info"; };
      kept = exception {
        rule = nonRoot;
        instance = "a/web";
      } { accept = true; };
      byGrant = reportOf granted { };
      byEntry = reportOf granted { exceptions = [ lowered ]; };
      byBoth = reportOf granted {
        exceptions = [
          lowered
          kept
        ];
      };
      raised = clusterOf granted {
        exceptions = [
          {
            rule = nonRoot;
            namespace = "a";
            level = "error";
          }
        ];
      };
      by = report: lib.unique (map (f: f.accepted.by) (ofRule nonRoot report.accepted));
    in
    (
      by byGrant == [ "grant" ]
      && ofRule nonRoot byGrant.findings == [ ]
      && by byEntry == [ ]
      && levelsOf nonRoot byEntry == [ "info" ]
      && by byBoth == [ "cluster" ]
      && ofRule nonRoot byBoth.findings == [ ]
      && lib.unique (map (f: f.severity) (ofRule nonRoot byBoth.accepted)) == [ "info" ]
      && evalFails raised
    )
    || throw "grant against exception: ${builtins.toJSON byEntry.summary} ${builtins.toJSON byBoth.summary}";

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
          } { accept = true; })
        ];
      };
      elsewhere = cluster {
        exceptions = [
          (exception {
            rule = own;
            instance = "a/other";
          } { accept = true; })
        ];
      };
      raised = failedOf package { levels.${own} = "error"; };
      star = cluster {
        exceptions = [
          (exception {
            rule = "*";
            namespace = "a";
          } { level = "info"; })
        ];
      };
      starRaised = failedOf package {
        exceptions = [
          {
            rule = "*";
            namespace = "a";
            level = "error";
          }
        ];
      };
      groups = cluster {
        exceptions =
          map
            (
              rule:
              exception {
                inherit rule;
                namespace = "a";
              } { level = "info"; }
            )
            [
              "architecture.*"
              "governance.*"
              "reliability.*"
              "scorecard.*"
              "security.*"
            ];
      };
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
      # `rule = "*"` matches the library's warnings. One entry for each
      # group of rules leaves them alone.
      && !(builtins.elem own (rulesOf star))
      && map (f: f.severity) (inReport star) == [ "info" ]
      && builtins.any (a: (a.rule or null) == own) starRaised
      && builtins.elem own (rulesOf groups)
      && inReport groups == [ ]
      && levelsOf probes groups.scorecardReport == [ "info" ]
      # With the scorecard off, no setting applies.
      && builtins.elem own (rulesOf disabled)
    )
    || throw "library warnings: ${builtins.toJSON (rulesOf default)} ${builtins.toJSON (inReport info)} ${builtins.toJSON raised}";

  # The `[K1113]` rewrite gives the setting of an earlier rule name to the
  # names that replaced it, so the printed settings build as they are.
  scorecard-levels-removed-options-use-the-new-names =
    let
      byRule.ruleOverrides.byRule."reliability.hasProbes".severity = "info";
      byNamespace.ruleOverrides.byNamespace.a."reliability.hasProbes".severity = "error";
      renamed.ruleOverrides.byRule."reliability.gracefulShutdown".severity = "warning";
    in
    rewrites [
      "scorecard.levels.\"reliability.hasLivenessProbe\" = { level = \"info\"; reason = \"...\"; };"
      "scorecard.levels.\"reliability.hasReadinessProbe\" = { level = \"info\"; reason = \"...\"; };"
      "`reliability.hasProbes` is now `reliability.hasLivenessProbe` and `reliability.hasReadinessProbe`."
    ] byRule
    && passes (pasted (web { }) byRule)
    && rewrites [
      "{ rule = \"reliability.hasLivenessProbe\"; namespace = \"a\"; level = \"error\"; }"
      "{ rule = \"reliability.hasReadinessProbe\"; namespace = \"a\"; level = \"error\"; }"
    ] byNamespace
    && passes (pasted (web { }) byNamespace)
    && rewrites [
      "scorecard.levels.\"reliability.hasTerminationGracePeriod\" = \"warning\";"
    ] renamed
    && passes (pasted (web { }) renamed);

  # Each form of the two removed options fails with `[K1113]`, and the fix
  # shows the cluster's own setting in the new form.
  scorecard-levels-removed-options-refused =
    let
      capNote = "Previously, scorecard.maxSeverity (\"warning\", the default) capped";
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
          "${capNote} ${probes} at `warning`"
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
    &&
      rewrites
        [ "scorecard.maxDefaultLevel = \"error\";" "caps only built-in rule and library warning levels" ]
        {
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
      builtins.length (builtins.filter (a: (a.id or null) == removedId) both) == 2
      && !(lib.hasInfix "Previously, scorecard.maxSeverity" text)
      && lib.hasInfix "{ rule = \"${nonRoot}\"; namespace = \"a\"; level = \"warning\"; reason = \"...\"; }" text
      || throw "both: ${text}"
    )
    # A removed option is refused with the scorecard off too. At `info` the
    # new cap also lowers the library's warnings, and the fix says so.
    &&
      rewrites
        [ "scorecard.maxDefaultLevel = \"info\";" "lowers them to `info` too" "library.noDnsInstance" ]
        {
          enable = false;
          maxSeverity = "info";
        }
    && !(lib.hasInfix "lowers them to `info` too" (rewriteText (web { }) { maxSeverity = "error"; }))
    && rewrites [ "Remove scorecard.ruleOverrides. Use `scorecard.levels." ] {
      ruleOverrides.byRule.${probes}.enabled = true;
    }
    # A name is printed as a Nix string, so the lines can be pasted.
    && rewrites [ "scorecard.levels.\"we\\\"ird\\\${x}\" = \"info\";" ] {
      ruleOverrides.byRule."we\"ird\${x}".severity = "info";
    }
    && builtins.isAttrs (pasted (web { }) { ruleOverrides.byRule."we\"ird\${x}".severity = "info"; })
    && evalFails (clusterOf (web { }) { ruleOverrides.byRule.${probes}.enabled = false; })
    && !(builtins.elem removedId (ids { }));

  # The settings that `[K1113]` prints give the result the old settings
  # gave. Each expected result is what Kix reported for the old setting at
  # the last commit that took it. Where the new form gives another result,
  # the fix says so, and tells how to keep the old one.
  scorecard-levels-rewrite-keeps-the-result =
    let
      grace = "reliability.hasTerminationGracePeriod";
      granted = web { meta.unsafe = [ "run-as-root" ]; };

      # What the old settings reported, as each rule's level, with who
      # accepted it in brackets.
      default = {
        "governance.hasDescription" = "info";
        ${probes} = "warning";
        ${grace} = "info";
        "security.hasNetworkPolicy" = "warning";
        ${nonRoot} = "warning";
        "security.readOnlyRootfs" = "warning";
      };
      allInfo = lib.mapAttrs (_: _: "info") default;

      resultOf =
        package: settings:
        let
          report = (clusterWith evalCaught.buildCluster package settings).scorecardReport;
          show = f: f.severity + lib.optionalString (f ? accepted) " (${f.accepted.by})";
        in
        lib.mapAttrs (_: fs: lib.concatStringsSep ", " (lib.unique (map show fs))) (
          builtins.groupBy (f: f.rule) (report.findings ++ report.accepted)
        );

      # True when the printed settings give `expected` and the fix names no
      # difference.
      keeps =
        old: expected:
        let
          text = rewriteText (web { }) old;
          got = resultOf (web { }) (pasted (web { }) old);
        in
        (got == expected && !(lib.hasInfix "Previously," text))
        || throw "rewrite of ${builtins.toJSON old}: ${builtins.toJSON got}\n${text}";

      # True when the fix holds every string in `needles`, the printed
      # settings give `printed`, and `advised`, which is the printed settings
      # changed as the fix says, gives `expected`.
      differs =
        {
          package ? web { },
          old,
          needles,
          printed,
          advised,
          expected,
        }:
        let
          text = rewriteText package old;
          new = pasted package old;
          got = {
            printed = resultOf package new;
            advised = resultOf package (advised new);
          };
        in
        (
          builtins.all (n: lib.hasInfix n text) needles
          && got.printed == printed
          && got.advised == expected
          && own (failedOf package (advised new)) == [ ]
        )
        || throw "rewrite of ${builtins.toJSON old}: ${builtins.toJSON got}\n${text}";
      own = builtins.filter (a: lib.hasPrefix "scorecard." (a.clusterOption or ""));
      without = name: settings: settings // { levels = removeAttrs (settings.levels or { }) [ name ]; };
    in
    keeps { ruleOverrides.byRule.${probes}.severity = "info"; } (default // { ${probes} = "info"; })
    && keeps { ruleOverrides.byRule.${probes}.enabled = false; } (removeAttrs default [ probes ])
    && keeps { ruleOverrides.byNamespace.a."reliability.*".severity = "info"; } (
      default // { ${probes} = "info"; }
    )
    && keeps { ruleOverrides.byNamespace."a*".${grace}.severity = "warning"; } (
      default // { ${grace} = "warning"; }
    )
    && keeps { ruleOverrides.byOwner."app-team".${probes}.severity = "info"; } (
      default // { ${probes} = "info"; }
    )
    && keeps { maxSeverity = "error"; } (default // { ${nonRoot} = "error"; })
    &&
      keeps
        {
          maxSeverity = "error";
          ruleOverrides.byRule.${probes}.severity = "error";
        }
        (
          default
          // {
            ${nonRoot} = "error";
            ${probes} = "error";
          }
        )
    # The old cap lowered a level that is now used as written. The capped
    # built-in level already is the old result for a rule built in at the
    # cap or above, so the setting is removed.
    && differs {
      old.ruleOverrides.byRule.${probes}.severity = "error";
      needles = [
        "capped ${probes} at `warning`"
        "To keep the previous behavior, remove the setting for ${probes}."
      ];
      printed = default // {
        ${probes} = "error";
      };
      advised = without probes;
      expected = default;
    }
    && differs {
      old.ruleOverrides.byRule.${nonRoot}.severity = "error";
      needles = [ "To keep the previous behavior, remove the setting for ${nonRoot}." ];
      printed = default // {
        ${nonRoot} = "error";
      };
      advised = without nonRoot;
      expected = default;
    }
    # A rule built in below the cap takes the cap's level, with no reason.
    && differs {
      old.ruleOverrides.byRule.${grace}.severity = "error";
      needles = [ "To keep the previous behavior, set ${grace} to \"warning\"." ];
      printed = default // {
        ${grace} = "error";
      };
      advised = new: new // { levels.${grace} = "warning"; };
      expected = default // {
        ${grace} = "warning";
      };
    }
    # A pattern that matches rules on both sides of the cap needs a reason.
    && differs {
      old.ruleOverrides.byNamespace.a."*".severity = "error";
      needles = [
        "set * (namespace a) to \"warning\" with a `reason`"
        "also matches `library.*` warnings for namespace a, so any matching library warning now fails the build"
      ];
      printed = lib.mapAttrs (_: _: "error") default;
      advised = _: {
        exceptions =
          map
            (rule: {
              inherit rule;
              namespace = "a";
              level = "warning";
              reason = why;
            })
            [
              "architecture.*"
              "governance.*"
              "reliability.*"
              "scorecard.*"
              "security.*"
            ];
      };
      expected = lib.mapAttrs (_: _: "warning") default;
    }
    # A byNamespace entry left a granted finding accepted. The entry of
    # `scorecard.exceptions` does not, and a narrower acceptance does.
    && differs {
      package = granted;
      old.ruleOverrides.byNamespace.a."security.*".severity = "info";
      needles = [
        "kept findings accepted when a package's `meta.unsafe` grant covered them"
        "`${nonRoot}`"
        "accept = true"
      ];
      printed = allInfo // {
        "architecture.noUnsafeGrants" = "info";
        ${probes} = "warning";
        ${nonRoot} = "info";
      };
      advised =
        new:
        new
        // {
          exceptions = new.exceptions ++ [
            {
              rule = nonRoot;
              instance = "a/web";
              accept = true;
              reason = why;
            }
          ];
        };
      expected = allInfo // {
        "architecture.noUnsafeGrants" = "info";
        ${probes} = "warning";
        ${nonRoot} = "info (cluster)";
      };
    }
    # Under one namespace, a pattern was first in attribute order and won
    # over an exact name. Now the exact name wins.
    && differs {
      old.ruleOverrides.byNamespace.a = {
        "*".severity = "info";
        ${probes}.severity = "warning";
      };
      needles = [
        "Now the exact rule name wins: ${probes} (namespace a) over * (namespace a)."
        "`kix build`, `kix plan`, `kix diff`, and `kix deploy` stop printing them"
      ];
      printed = allInfo // {
        ${probes} = "warning";
      };
      advised = new: new // { exceptions = builtins.filter (e: e.rule == "*") new.exceptions; };
      expected = allInfo;
    }
    # Two patterns that gave different levels now stop the build where both
    # match.
    && (
      let
        old.ruleOverrides.byNamespace = {
          a."reliability.*".severity = "info";
          "a*"."*".severity = "warning";
        };
        text = rewriteText (web { }) old;
      in
      (
        lib.hasInfix "fail the build when both match the same finding" text
        && lib.hasInfix "reliability.* (namespace a) and * (namespace a*)" text
        && evalFails (clusterOf (web { }) (pasted (web { }) old))
      )
      || throw "two patterns: ${text}"
    )
    # A byRule setting won over the other two sections, and byOwner won
    # over byNamespace.
    && (
      let
        text = rewriteText (web { }) {
          ruleOverrides = {
            byRule.${probes}.severity = "info";
            byNamespace.a."reliability.*".severity = "warning";
            byOwner."app-team".${nonRoot}.severity = "info";
            byNamespace.a.${nonRoot}.severity = "warning";
          };
        };
      in
      (
        lib.hasInfix "so these scoped entries now take effect: reliability.* (namespace a) for ${probes}." text
        && lib.hasInfix "Now `namespace` overrides `owner` when both match: ${nonRoot} (namespace a) over ${nonRoot} (owner app-team)." text
      )
      || throw "sections: ${text}"
    );

  # `kix.scorecard.effectiveSeverity` reads the new options, down to the
  # place the caller names, and refuses the earlier name of a rule and the
  # name of a rule that several rules replaced.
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
      accepted = {
        rule = nonRoot;
        instance = "a/web";
        container = "init";
        accept = true;
        reason = why;
      };
      old = builtins.tryEval (severityOf { } { rule = "reliability.gracefulShutdown"; });
      split =
        (helpers.loadCaughtFull ../../vocab/default.nix { inherit lib; }).scorecard.effectiveSeverity
          {
            rule = "reliability.hasProbes";
            namespaceName = "a";
            clusterConfig.scorecard.enable = true;
          };
      splitRecord = builtins.head (helpers.records split.thrown);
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
      # A finding that an entry accepts does not stop the build, so the
      # helper returns null for it, and only where the entry reaches.
      &&
        severityOf { exceptions = [ accepted ]; } {
          instanceName = "web";
          container = "init";
        } == null
      && severityOf { exceptions = [ accepted ]; } { instanceName = "web"; } == "error"
      && !old.success
      && splitRecord.id == "K1272"
      && lib.hasInfix "`reliability.hasProbes` is now `reliability.hasLivenessProbe` and `reliability.hasReadinessProbe`." splitRecord.message
      && severityOf { } { rule = "reliability.hasTerminationGracePeriod"; } == "info"
      && severityOf { } { rule = "reliability.hasReadinessProbe"; } == "warning"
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
