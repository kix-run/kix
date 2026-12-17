# Tests for the warning names a package declares (`meta.warnings` and
# `meta.name`, core/package-warnings.nix): the name a warning takes, the
# declarations and the `rule` values the build refuses, and the cluster's
# scorecard settings for a declared name.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  k8s,
  mkCluster,
  kixlib,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  evalCaught = helpers.loadCaught ../../eval {
    inherit lib k8s;
    self = ../../../..;
    kixlib = helpers.loadCaught ../../vocab { inherit lib; };
  };
  errors = import ../../core/error.nix { inherit lib; };
  registry = import ../../rules/registry.nix { inherit lib; };
  sourceLines = import ../source-lines.nix { inherit lib; };
  caughtNames = helpers.caughtSentences ../../core/package-warnings.nix { inherit lib; };
  metaLib = import ../../meta.nix { inherit lib; };
  packagesByLevel = import ../../../packages/by-level.nix { inherit lib; };

  why = "A test.";
  full = "package.shop.diskTooSmall";

  declares = {
    name = "shop";
    warnings = {
      diskTooSmall.description = "The data volume is smaller than the software needs";
      slowStart = {
        description = "The software starts slowly with this setting";
        level = "info";
      };
    };
  };

  # A package with one ConfigMap. `meta` is added to its `meta`, and
  # `extra` to the package, as `warnings` and `deps`. `resourceWarnings`
  # are attached to the ConfigMap as `_warnings`.
  package =
    {
      meta ? declares,
      extra ? { },
      resourceWarnings ? [ ],
      name ? "main",
    }:
    {
      meta = {
        version = "test";
        owner = "app-team";
      }
      // meta;
      build =
        { self, scope, ... }:
        {
          cm =
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              inherit name;
            }
            // {
              _warnings = resourceWarnings;
            };
          root = self.cm;
        };
    }
    // extra;

  returns = warnings: package { extra.warnings = _: warnings; };

  small = {
    rule = "diskTooSmall";
    message = "The disk is small.";
  };

  modulesOf = shop: settings: [
    {
      scorecard = {
        enable = true;
      }
      // settings;
      instances.a.shop.package = shop;
    }
  ];
  clusterOf = shop: settings: mkCluster (modulesOf shop settings);
  # The names of the warnings the instance `a/shop` raised.
  ownOf = cluster: builtins.filter (w: (w.instance or null) == "a/shop") cluster.diagnostics.warnings;
  rulesOf = cluster: map (w: w.rule) (ownOf cluster);
  failedOf =
    modules:
    (evalCaught.buildCluster {
      name = "test";
      inherit modules;
    }).diagnostics.failedAssertions;
  textOf = a: "${a.message} ${a.fix or ""}";
  # True when the cluster fails the build with an assertion whose text
  # holds every string in `needles`.
  refuses =
    needles: modules:
    let
      all = failedOf modules;
    in
    builtins.any (a: builtins.all (n: lib.hasInfix n (textOf a)) needles) all
    || throw "expected ${builtins.toJSON needles} in: ${builtins.toJSON (map textOf all)}";

  # The text of the refusal of warning `w` from a package with `meta`.
  namingRefusal =
    meta: w:
    (caughtNames.namer {
      instance = "a/shop";
    } meta w).thrown or (throw "the warning was not refused");
in
{
  # A warning that sets `rule` to a short name the package declares takes
  # the full name. One that sets no `rule` keeps `library.packageWarning`.
  package-warning-names-declared-name-used =
    let
      rules = rulesOf (
        clusterOf (returns [
          small
          "unnamed"
          {
            rule = "library.metricsApiUnverified";
            message = "a library name";
          }
        ]) { }
      );
    in
    rules == [
      full
      "library.packageWarning"
      "library.metricsApiUnverified"
    ]
    || throw "names: ${builtins.toJSON rules}";

  # A `deps.<name>.warnings` function and a resource's `_warnings` are the
  # package's own, so a short name there is one the package declares.
  package-warning-names-deps-and-resource-warnings =
    let
      cluster = mkCluster [
        {
          instances.a.db.package = package {
            meta = { };
            name = "db";
          };
          instances.a.shop.package = package { extra.deps.db.warnings = _: [ small ]; } // {
            build =
              {
                self,
                scope,
                db,
                ...
              }:
              {
                cm =
                  scope.mkResource {
                    apiVersion = "v1";
                    kind = "ConfigMap";
                    name = "main";
                  }
                  // {
                    _warnings = [
                      (small // { message = "On the resource."; })
                      "unnamed on the resource"
                    ];
                  };
                root = self.cm;
              };
          };
        }
      ];
      got = lib.sort (a: b: a < b) (map (w: "${w.rule} ${w.dependency or "-"}") (ownOf cluster));
    in
    got == [
      "library.packageWarning -"
      "package.shop.diskTooSmall -"
      "package.shop.diskTooSmall db"
    ]
    || throw "names: ${builtins.toJSON got}";

  # A short name the package does not declare stops the build, and the fix
  # gives the nearest declared name. So does a full name the package wrote
  # itself.
  package-warning-names-undeclared-refused =
    let
      misspelt = namingRefusal declares {
        rule = "diskToSmall";
        message = "m";
      };
      none = namingRefusal { } small;
      written = namingRefusal declares {
        rule = full;
        message = "m";
      };
      fails = v: !(builtins.tryEval (builtins.deepSeq v v)).success;
    in
    (
      lib.hasInfix "Warning sets `rule = \"diskToSmall\"`, which is not declared in meta.warnings." misspelt
      && lib.hasInfix "Did you mean `diskTooSmall`? " misspelt
      && lib.hasInfix "and set meta.name, or omit `rule`." none
      && lib.hasInfix "Package warnings take the short name from meta.warnings" written
      && fails (
        rulesOf (
          clusterOf (returns [
            {
              rule = "diskToSmall";
              message = "m";
            }
          ]) { }
        )
      )
      && fails (
        rulesOf (
          clusterOf (package {
            resourceWarnings = [
              {
                rule = "noSuchName";
                message = "m";
              }
            ];
          }) { }
        )
      )
    )
    || throw "refusals: ${misspelt} / ${none} / ${written}";

  # A declaration in the wrong form fails the build: no `meta.name`, a
  # name or a short name in the wrong form, no description, an unknown
  # level, and an unknown key. `meta.warnings` in a form other than an
  # attribute set and a missing `meta.name` fail together.
  package-warning-names-bad-declaration-refused =
    let
      bad = meta: needles: refuses needles (modulesOf (package { inherit meta; }) { });
      entry = warnings: {
        name = "shop";
        inherit warnings;
      };
    in
    bad { inherit (declares) warnings; } [
      "but meta.name is not set"
      "Set meta.name to the package's name"
    ]
    && bad { warnings = [ "The data volume is small" ]; } [
      "meta.warnings must be an attribute set, got `list`."
    ]
    && bad { warnings = [ "The data volume is small" ]; } [
      "meta.warnings is set, but meta.name is not set."
    ]
    && bad (declares // { name = "experimental/shop"; }) [
      "meta.name is \"experimental/shop\", which is not a valid package name. Kix stopped the build."
    ]
    && bad (declares // { name = "my.shop"; }) [ "is not a valid package name" ]
    && bad (declares // { name = "Shop"; }) [ "is not a valid package name" ]
    && bad (entry { "disk.small".description = "d"; }) [
      "`disk.small`, which is not a valid warning name"
    ]
    && bad (entry { DiskSmall.description = "d"; }) [ "which is not a valid warning name" ]
    && bad (entry { diskTooSmall = { }; }) [ "meta.warnings.diskTooSmall is missing `description`." ]
    &&
      bad
        (entry {
          diskTooSmall = {
            description = "d";
            level = "off";
          };
        })
        [
          "meta.warnings.diskTooSmall.level is \"off\", which is not a valid built-in warning level."
          "Set meta.warnings.diskTooSmall.level to \"info\", \"warning\", or \"error\""
        ]
    &&
      bad
        (entry {
          diskTooSmall = {
            description = "d";
            severity = "info";
          };
        })
        [
          "meta.warnings.diskTooSmall sets unknown field `severity`. Allowed fields are `description` and `level`"
        ]
    && failedOf (modulesOf (package { meta.name = "shop"; }) { }) == [ ];

  # The declared level is the warning's built-in level. `scorecard.levels`
  # sets another, and `scorecard.maxDefaultLevel`, which is `warning`
  # unless the cluster sets it, caps the declared one.
  package-warning-names-levels =
    let
      shop = returns [
        small
        {
          rule = "slowStart";
          message = "Slow.";
        }
      ];
      loud = package {
        meta = declares // {
          warnings.diskTooSmall = {
            description = "d";
            level = "error";
          };
        };
        extra.warnings = _: [ small ];
      };
      default = clusterOf shop { };
      off = clusterOf shop {
        levels.${full} = {
          level = "off";
          reason = why;
        };
      };
      raisedInfo = clusterOf shop { levels."package.shop.slowStart" = "warning"; };
      capped = clusterOf loud { };
      reported = c: map (f: "${f.rule} ${f.severity}") c.scorecardReport.findings;
      errorsOf = modules: map (a: a.rule or null) (failedOf modules);
    in
    (
      rulesOf default == [ full ]
      && builtins.elem "package.shop.slowStart info" (reported default)
      && rulesOf off == [ ]
      &&
        lib.sort (a: b: a < b) (rulesOf raisedInfo) == [
          full
          "package.shop.slowStart"
        ]
      && builtins.elem full (errorsOf (modulesOf loud { maxDefaultLevel = "error"; }))
      && builtins.elem full (errorsOf (modulesOf shop { levels.${full} = "error"; }))
      && rulesOf capped == [ full ]
      && !(builtins.elem full (errorsOf (modulesOf loud { })))
    )
    || throw "levels: ${builtins.toJSON (rulesOf default)} ${builtins.toJSON (reported default)} ${builtins.toJSON (rulesOf raisedInfo)}";

  # `scorecard.enable = false` stops the policy rules and the report. The
  # levels the cluster sets and the levels a package declares still apply
  # to warnings.
  package-warning-names-levels-with-scorecard-off =
    let
      off = {
        enable = false;
      };
      errorsOf = modules: map (a: a.rule or null) (failedOf modules);
      loud = package {
        meta = declares // {
          warnings.diskTooSmall = {
            description = "d";
            level = "error";
          };
        };
        extra.warnings = _: [ small ];
      };
      # The package sets no `meta.description`, so `governance.hasDescription`
      # reports it when the rules run.
      described =
        levels: modulesOf (package { }) (levels // { levels."governance.hasDescription" = "error"; });
    in
    (
      builtins.elem "library.packageWarning" (
        errorsOf (modulesOf (returns [ "unnamed" ]) (off // { levels."library.packageWarning" = "error"; }))
      )
      && builtins.elem full (errorsOf (modulesOf loud (off // { maxDefaultLevel = "error"; })))
      && builtins.elem full (
        errorsOf (modulesOf (returns [ small ]) (off // { levels.${full} = "error"; }))
      )
      && failedOf (described off) == [ ]
      && (mkCluster (described off)).scorecardReport == null
      && failedOf (described { }) != [ ]
    )
    || throw "levels with the scorecard off: ${builtins.toJSON (map textOf (failedOf (described off)))}";

  # An entry of `scorecard.exceptions` takes a declared name or a pattern
  # over a package's names.
  package-warning-names-exceptions =
    let
      shop = returns [
        small
        "unnamed"
      ];
      at =
        rule:
        clusterOf shop {
          exceptions = [
            {
              inherit rule;
              instance = "a/shop";
              accept = true;
              reason = why;
            }
          ];
        };
      accepted = c: map (f: f.rule) c.scorecardReport.accepted;
    in
    (
      rulesOf (at full) == [ "library.packageWarning" ]
      && accepted (at full) == [ full ]
      && rulesOf (at "package.shop.*") == [ "library.packageWarning" ]
      && accepted (at "package.*") == [ full ]
    )
    || throw "exceptions: ${builtins.toJSON (rulesOf (at full))} ${builtins.toJSON (accepted (at full))}";

  # A `package.*` name that no package of the cluster declares is refused
  # with `[K7580]`, and the fix gives the nearest declared name. A package
  # that the cluster does not use declares nothing there.
  package-warning-names-unknown-name-in-settings-refused =
    let
      shop = returns [ small ];
    in
    refuses
      [
        "In scorecard.levels, `package.shop.diskToSmall` matches no rule"
        "no warning declared by a package in this cluster"
        "Did you mean `${full}` instead of `package.shop.diskToSmall`? "
      ]
      (
        modulesOf shop {
          levels."package.shop.diskToSmall" = "error";
        }
      )
    &&
      refuses
        [
          "In scorecard.exceptions entry 1 (rule = \"package.other.*\"; namespace = \"a\"), `package.other.*`"
        ]
        (
          modulesOf shop {
            exceptions = [
              {
                rule = "package.other.*";
                namespace = "a";
                level = "error";
              }
            ];
          }
        )
    && refuses [ "In scorecard.levels, `${full}` matches no rule" ] (
      modulesOf (package { meta = { }; }) { levels.${full} = "error"; }
    )
    && refuses [
      "lowers `${full}` from its built-in level `warning` to `info` without a non-empty `reason`"
    ] (modulesOf shop { levels.${full} = "info"; });

  # Two packages that declare one full name with another level fail the
  # build. The same level twice is accepted, whatever the descriptions
  # say, so a rework of a package may reword one.
  package-warning-names-conflicting-declarations-refused =
    let
      redeclares =
        entry:
        package {
          name = "other";
          meta = declares // {
            warnings = declares.warnings // {
              diskTooSmall = entry;
            };
          };
        };
      both = second: [
        {
          instances.a.shop.package = package { };
          instances.b.shop.package = second;
        }
      ];
    in
    refuses
      [
        "Two packages in this cluster declare warning `${full}` with different levels"
        "a/shop declares level `warning`"
        "b/shop declares level `error`"
      ]
      (
        both (redeclares {
          description = "Another thing";
          level = "error";
        })
      )
    &&
      failedOf (
        both (package {
          name = "again";
        })
      ) == [ ]
    &&
      failedOf (
        both (redeclares {
          description = "The same thing in other words";
        })
      ) == [ ];

  # A warning that a cluster hook returns, or attaches to a resource it
  # builds, is not the package's. A short name the package declares is
  # refused there, and a hook's warning without `rule` keeps the name it
  # has for any package.
  package-warning-names-hook-warnings-are-not-the-packages =
    let
      withHook =
        hook:
        mkCluster [
          {
            hooks.instanceProcessors.probe = hook;
            instances.a.shop.package = package { };
          }
        ];
      returning =
        warnings:
        withHook (_: {
          inherit warnings;
        });
      attaching =
        warnings:
        withHook (ctx: {
          resources = [
            (
              ctx.emit.mkResource {
                apiVersion = "v1";
                kind = "ConfigMap";
                name = "processed";
              }
              // {
                _warnings = warnings;
              }
            )
          ];
        });
      fails = c: !(builtins.tryEval (builtins.deepSeq (rulesOf c) true)).success;
      named = {
        rule = full;
        message = "m";
      };
      got = rulesOf (returning [ "from a hook" ]) ++ rulesOf (attaching [ "on a hook's resource" ]);
    in
    (
      got == [
        "library.hookWarning"
        "library.packageWarning"
      ]
      && fails (returning [ small ])
      && fails (returning [ named ])
      && fails (attaching [ small ])
      && fails (attaching [ named ])
    )
    || throw "hook warnings: ${builtins.toJSON got}";

  # Only the code that names a package's warning gives a `package.*` name.
  # An error, and a warning the library builds itself, refuse one. A
  # package's warning that the cluster raised to an error keeps its name in
  # the error.
  package-warning-names-only-the-namer-gives-package-names =
    let
      fails = v: !(builtins.tryEval (builtins.deepSeq v v)).success;
      inError = errors.text {
        ruleProblem = registry.ruleProblem { };
        errors = [
          {
            rule = full;
            message = "m";
          }
        ];
      };
      raised =
        ((helpers.loadCaughtFull ../../meta.nix { inherit lib; }).collectClusterDiagnostics {
          clusterName = "test";
          allInstancesList = [ ];
          ruleNames.${full} = { };
          extraAssertions = [
            (
              small
              // {
                assertion = false;
                rule = full;
                instance = "a/shop";
              }
            )
          ];
        }).assertionCheck.thrown;
    in
    (
      lib.hasInfix "`rule` \"${full}\" is not a known finding name" inError
      && fails (
        errors.warning null {
          rule = full;
          message = "m";
        }
      )
      &&
        errors.warningFor
          {
            instance = "a/shop";
            packageWarnings.${full} = { };
          }
          {
            rule = full;
            message = "m";
          } == {
          instance = "a/shop";
          rule = full;
          message = "m";
        }
      && lib.hasInfix "${full}: a/shop: The disk is small." raised
      && !(lib.hasInfix "omitted an invalid field" raised)
    )
    || throw "package names elsewhere: ${inError} / ${raised}";

  # A package's warning with a declared name and a field in the wrong form
  # stops evaluation with an error that keeps the name and refuses only the
  # wrong field.
  package-warning-names-declared-name-kept-in-refusal =
    let
      thrown =
        ((helpers.caught ../../core/error.nix { inherit lib; }).warningFor
          {
            instance = "a/shop";
            packageWarnings.${full} = { };
            ruleProblem = registry.ruleProblem { ${full} = { }; };
          }
          {
            rule = full;
            option = "config.size";
            message = "m";
          }
        ).thrown;
    in
    (
      lib.hasPrefix "${full}: a/shop: m\n" thrown
      && lib.hasInfix "`option` \"config.size\" starts with `config.`" thrown
      && !(lib.hasInfix "is not a known finding name" thrown)
    )
    || throw "declared name in a refusal: ${thrown}";

  # Every short name a package of Kix's own set declares is the `rule` of
  # a warning in the package's source.
  package-warning-names-in-repo-names-are-used =
    let
      unused =
        lib.concatMap
          (
            level:
            lib.concatLists (
              lib.mapAttrsToList (
                folder: pkg:
                let
                  meta = metaLib.peekPackageMeta {
                    package = pkg;
                    inherit kixlib;
                  };
                  source = lib.concatMapStrings builtins.readFile (
                    sourceLines.nixFiles (../../../packages + "/${level}/${folder}")
                  );
                in
                map (short: "${level}/${folder}: ${short}") (
                  builtins.filter (short: !(sourceLines.contains "rule = \"${short}\";" source)) (
                    builtins.attrNames (meta.warnings or { })
                  )
                )
              ) packagesByLevel.${level}
            )
          )
          [
            "stable"
            "experimental"
          ];
    in
    unused == [ ] || throw "declared warning names no warning uses: ${builtins.toJSON unused}";

  # A package of Kix's own set that sets `meta.name` sets it to the name of
  # its folder, and every package that declares warning names sets one.
  package-warning-names-in-repo-name-is-folder =
    let
      wrong =
        lib.concatMap
          (
            level:
            builtins.filter (n: n != null) (
              lib.mapAttrsToList (
                folder: pkg:
                let
                  meta = metaLib.peekPackageMeta {
                    package = pkg;
                    inherit kixlib;
                  };
                in
                if (meta ? name || meta ? warnings) && (meta.name or null) != folder then
                  "${level}/${folder}"
                else
                  null
              ) packagesByLevel.${level}
            )
          )
          [
            "stable"
            "experimental"
          ];
    in
    wrong == [ ] || throw "meta.name is not the folder name in: ${builtins.toJSON wrong}";
}
