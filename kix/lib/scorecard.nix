# Decide the level of every finding and build the scorecard report.
#
# `resolve` is the one function that decides what a cluster reports for a
# finding. It takes the most specific matching entry of `scorecard.exceptions`,
# then the package's acceptance unless
# `scorecard.levels.<rule>.honorPackageAcceptances` is false, then
# `scorecard.levels`, then the rule's own level, capped at
# `scorecard.maxDefaultLevel` when Kix or a package sets it. The four
# `evaluate*Rules` functions share one body, `evaluate`, and
# `resolveWarnings` puts the library's warnings through `resolve` too.
#
# A builder call's `accept` entries are checked here (`checkAcceptances`), and
# an entry that covers no finding becomes a `scorecard.unusedAcceptance`
# finding. `settingProblems` checks the cluster's own settings, and
# `errorAssertions` turns each finding at `error` into a failed assertion.

{ lib }:

let
  inherit (import ./core/error.nix { inherit lib; }) fail;
  inherit (import ./core/util.nix { inherit lib; }) discardContextDeep;
  registry = import ./rules/registry.nix { inherit lib; };
  builtInRules = import ./rules { inherit lib; };
  # The levels a cluster may write, lowest first. `off` means that the
  # finding is not reported at all. A rule's own `severity` is one of the
  # other three.
  levelRank = {
    off = -1;
    info = 0;
    warning = 1;
    error = 2;
  };
  severities = lib.remove "off" (builtins.attrNames levelRank);

  matchPattern =
    pattern: value:
    if pattern == "*" then
      true
    else if lib.hasSuffix "*" pattern then
      lib.hasPrefix (lib.removeSuffix "*" pattern) value
    else
      pattern == value;

  validLevels = [
    "manifest"
    "package"
    "namespace"
    "cluster"
  ];

  isValidSeverity = s: builtins.elem s severities;
  isValidLevel = l: builtins.elem l validLevels;

  # Validate both vocabularies before running any rule. An unknown level would
  # otherwise match no filter, while an unknown severity would be treated as
  # a warning.
  checkLevel =
    ruleName: rule:
    let
      level = rule.level or null;
    in
    if level == null then
      fail {
        message = "scorecard rule '${ruleName}' declares no level.";
        fix = "Set the level to one of: ${lib.concatStringsSep ", " validLevels}.";
      }
    else if !(isValidLevel level) then
      fail "scorecard rule '${ruleName}' has level '${toString level}', which is not one of: ${lib.concatStringsSep ", " validLevels}. A rule at an unknown level is never evaluated."
    else
      null;

  checkSeverity =
    ruleName: severity: source:
    if severity == null || isValidSeverity severity then
      null
    else
      fail "scorecard rule '${ruleName}' has severity '${toString severity}'${source}, which is not one of: ${lib.concatStringsSep ", " severities}.";

  flattenRules =
    rules:
    lib.concatLists (
      lib.mapAttrsToList (
        category: categoryRules:
        if builtins.isAttrs categoryRules then
          lib.mapAttrsToList (
            ruleName: rule:
            let
              name = "${category}.${ruleName}";
            in
            builtins.seq (checkLevel name rule) (
              builtins.seq (checkSeverity name (rule.severity or null) "") {
                inherit name rule;
              }
            )
          ) categoryRules
        else
          [ ]
      ) rules
    );

  # The targets an entry of `scorecard.exceptions` may name, narrowest first.
  # An entry reaches as far as the narrowest target it names.
  reachOrder = [
    "container"
    "object"
    "instance"
    "namespace"
    "owner"
  ];

  reachOf = e: lib.lists.findFirstIndex (t: (e.${t} or null) != null) null reachOrder;

  # The targets that take a prefix pattern such as `preview-*`. The others
  # take an exact name.
  patternTargets = [
    "namespace"
    "owner"
  ];
  matchTarget = t: if builtins.elem t patternTargets then matchPattern else (a: b: a == b);

  isPattern = lib.hasSuffix "*";

  # Return every rule definition by name: the built-in rules, the rules Kix
  # reports itself, and `clusterRules`, which is the cluster's
  # `scorecard.rules`.
  definitionsOf =
    clusterRules:
    builtins.listToAttrs (
      map (r: lib.nameValuePair r.name r.rule) (
        flattenRules builtInRules ++ flattenRules reservedRules ++ flattenRules clusterRules
      )
    );

  builtInNames = map (r: r.name) (flattenRules builtInRules);

  libraryNames = builtins.filter (lib.hasPrefix "library.") registry.names;

  # Write an entry of `scorecard.exceptions` as the Nix text a message
  # shows. `e` holds `rule`, one target, and `level` or `accept`.
  exceptionText =
    e: needsReason:
    "{ ${
      lib.concatMapStrings (t: "${t} = ${lib.strings.escapeNixString e.${t}}; ") (
        builtins.filter (t: (e.${t} or null) != null) ([ "rule" ] ++ lib.reverseList reachOrder)
      )
    }${
      if e.accept or false then "accept = true; " else "level = ${lib.strings.escapeNixString e.level}; "
    }${lib.optionalString needsReason "reason = \"...\"; "}}";

  # Return the value of `scorecard.levels.<rule>` as `{ level; reason;
  # honorPackageAcceptances; }`. A bare level is the short form of a set that
  # holds only `level`.
  levelSetting =
    v:
    if builtins.isString v then
      {
        level = v;
        reason = null;
        honorPackageAcceptances = true;
      }
    else
      {
        level = v.level or null;
        reason = v.reason or null;
        honorPackageAcceptances = v.honorPackageAcceptances or true;
      };

  # Return the entries of `scorecard.exceptions`, each with `index`, its
  # position in the list counted from 1.
  exceptionsOf = settings: lib.imap1 (index: e: e // { inherit index; }) (settings.exceptions or [ ]);

  # Return true when entry `e` names a target and either sets a level other
  # than `off` or accepts. Any other entry is malformed and matches nothing.
  # `settingProblems` reports it.
  wellFormed =
    e:
    ((e.level or null) != null) != (e.accept or false)
    && (e.level or null) != "off"
    && reachOf e != null;

  # Return false for a rule that no entry of `scorecard.exceptions` may
  # accept. A rule's `acceptable = false` binds packages only.
  clusterMayAccept = rule: rule.acceptableByCluster or true;

  # Return true when exception `e` applies to rule `ruleName` at `target`.
  # Every target the entry names must match. An accepting entry does not
  # apply to a rule that the cluster cannot accept.
  exceptionMatches =
    {
      ruleName,
      rule,
      target,
    }:
    e:
    wellFormed e
    && matchPattern e.rule ruleName
    && builtins.all (
      t: (e.${t} or null) == null || ((target.${t} or null) != null && matchTarget t e.${t} target.${t})
    ) reachOrder
    && !((e.accept or false) && !(clusterMayAccept rule));

  describeException =
    e:
    "entry ${toString e.index} (${
      lib.concatMapStringsSep "; " (t: "${t} = \"${e.${t}}\"") (
        builtins.filter (t: (e.${t} or null) != null) ([ "rule" ] ++ lib.reverseList reachOrder)
      )
    })";

  # Return the entry of `matching` that wins for rule `ruleName`, or null.
  # The narrowest reach wins. Among entries of that reach, one that names
  # the rule exactly wins over one that names it by pattern. Entries that
  # are still equal and set different results stop evaluation. When they
  # set the same result, the first in the list wins, so its `reason` is the
  # one a report shows.
  narrowest =
    ruleName: matching:
    let
      ranked = map (e: e // { reach = reachOf e; }) matching;
      best = builtins.foldl' (a: e: if a == null || e.reach < a then e.reach else a) null ranked;
      atBest = builtins.filter (e: e.reach == best) ranked;
      exact = builtins.filter (e: e.rule == ruleName) atBest;
      candidates = if exact != [ ] then exact else atBest;
      resultOf = e: if e.accept or false then "accept" else e.level;
      first = builtins.head candidates;
      other = lib.findFirst (e: resultOf e != resultOf first) null candidates;
    in
    if matching == [ ] then
      null
    else if other != null then
      fail {
        clusterOption = "scorecard.exceptions";
        message = "Conflicting entries in scorecard.exceptions match the same `${ruleName}` finding with equally specific targets: ${describeException first} sets `${resultOf first}`, and ${describeException other} sets `${resultOf other}`.";
        fix = "Remove one entry, set both to the same result, or add a narrower target to one of them. Targets from narrowest to widest: ${lib.concatStringsSep ", " reachOrder}. When targets are equally specific, an exact rule name wins over a `*` pattern.";
      }
    else
      first;

  # Return the level a rule has before any cluster setting: its own
  # `severity`, or `ruleDefaults.severity`, or `warning`.
  builtInLevel =
    settings: ruleName: rule:
    let
      level = rule.severity or (settings.ruleDefaults or { }).severity or "warning";
    in
    builtins.seq (checkSeverity ruleName level "") level;

  # Decide what a cluster reports for one finding of rule `ruleName`. This
  # function owns the order of precedence of every setting:
  #
  # 1. The entry of `scorecard.exceptions` that matches `target` and that
  #    `narrowest` picks.
  # 2. `acceptance`, which is the package's `accept` entry for the
  #    finding, unless `scorecard.levels.<rule>` sets
  #    `honorPackageAcceptances = false`.
  # 3. `scorecard.levels.<rule>`.
  # 4. The rule's own level, which `scorecard.maxDefaultLevel` caps except
  #    for a rule that the cluster defines in `scorecard.rules`.
  #
  # `settings` holds the cluster's `scorecard` options: `levels`,
  # `exceptions`, `maxDefaultLevel`, `rules`, and `ruleDefaults`. `rule` is the rule's
  # definition. `target` says where the finding is, as `{ namespace; owner;
  # instance; object; container; }`, each null or absent when the finding
  # names none. `instance` is "<namespace>/<name>" and `object` is
  # "<Kind>/<name>".
  #
  # Return `{ severity; defaultSeverity; accepted; exceptions; aboveCap; }`.
  # `severity` is the level without any acceptance, or null when the finding
  # is off. `accepted` is `{ by; reason; }` or null. `exceptions` lists the
  # index of every accepting entry of `scorecard.exceptions` that matches,
  # whichever entry won. `aboveCap` is true when a cluster's own rule reports
  # at a level the cap would lower.
  resolve =
    {
      settings ? { },
      ruleName,
      rule,
      target ? { },
      acceptance ? null,
    }:
    let
      defaultSeverity = builtInLevel settings ruleName rule;
      cap = settings.maxDefaultLevel or "error";
      overCap = levelRank.${defaultSeverity} > levelRank.${cap};
      # Either part of a rule's name can hold a dot.
      ofCluster =
        !(builtins.elem ruleName builtInNames)
        && builtins.any (
          category:
          lib.any (rule: "${category}.${rule}" == ruleName) (builtins.attrNames settings.rules.${category})
        ) (builtins.attrNames (settings.rules or { }));
      capped = if overCap && !ofCluster then cap else defaultSeverity;
      ruleSetting =
        if (settings.levels or { }) ? ${ruleName} then
          levelSetting settings.levels.${ruleName}
        else
          levelSetting { };

      matching = builtins.filter (exceptionMatches {
        inherit ruleName rule target;
      }) (exceptionsOf settings);
      winner = narrowest ruleName matching;
      levelWinner = narrowest ruleName (builtins.filter (e: (e.level or null) != null) matching);

      level =
        if levelWinner != null then
          levelWinner.level
        else if ruleSetting.level != null then
          ruleSetting.level
        else
          capped;
      accepts = winner != null && (winner.accept or false);
    in
    {
      inherit defaultSeverity;
      severity = if level == "off" then null else level;
      aboveCap = levelWinner == null && ruleSetting.level == null && overCap && ofCluster;
      accepted =
        if accepts then
          {
            by = "cluster";
            reason = winner.reason or null;
          }
        else if winner == null && ruleSetting.honorPackageAcceptances then
          acceptance
        else
          null;
      exceptions = map (e: e.index) (builtins.filter (e: e.accept or false) matching);
    };

  # Return false when no finding of rule `ruleName` can be reported, so its
  # check need not run: `scorecard.levels` turns the rule off and no entry
  # of `scorecard.exceptions` sets a level for it.
  mayReport =
    settings: ruleName:
    !(
      (levelSetting ((settings.levels or { }).${ruleName} or { })).level == "off"
      && !(builtins.any (
        e:
        matchPattern e.rule ruleName
        && !(builtins.elem (e.level or null) [
          null
          "off"
        ])
      ) (settings.exceptions or [ ]))
    );

  checkAppliesTo =
    rule: ctx: if rule ? appliesTo && rule.appliesTo != null then rule.appliesTo ctx else true;

  # Build the finding a report holds from what a rule's check returned and
  # from `resolved`, the result of `resolve` for it.
  mkFinding =
    {
      ruleName,
      resolved,
      level,
      finding,
      namespaceName ? null,
      instanceName ? null,
      resourceKind ? null,
      resourceName ? null,
      tags ? [ ],
    }:
    {
      rule = ruleName;
      # A finding marked `detail` backs up another finding of the same rule,
      # so it is reported as `info`, which `kix check` lists only with `-v`.
      severity =
        if resolved.severity != null && (finding.detail or false) then "info" else resolved.severity;
      inherit (resolved) defaultSeverity;
      inherit level;
      namespace = namespaceName;
      instance = instanceName;
      kind = resourceKind;
      resource = resourceName;
      container = finding.container or null;
      message = finding.message or "check failed";
      inherit tags;
    }
    # The change record of the rules that the cap no longer lowers.
    // lib.optionalAttrs resolved.aboveCap { id = "K5849"; }
    // lib.optionalAttrs (finding.detail or false) { detail = true; }
    // lib.optionalAttrs (finding ? id) { inherit (finding) id; }
    // lib.optionalAttrs (resolved.accepted != null) { inherit (resolved) accepted; }
    // lib.optionalAttrs (resolved.exceptions != [ ]) { inherit (resolved) exceptions; };

  isOff = f: f.severity == null;

  isAccepted = f: f ? accepted;

  # Return true when the `accept` entry `entry` covers finding `f`. An entry
  # without a container covers every container of the object.
  covers =
    entry: f:
    f.rule == entry.rule && (entry.container == null || (f.container or null) == entry.container);

  # Return the acceptance a package gives finding `finding` of rule
  # `ruleName`, or null: the first of its `accept` entries that covers the
  # finding.
  packageAcceptance =
    {
      ruleName,
      accept,
      finding,
    }:
    let
      entry = lib.findFirst (
        e:
        covers e {
          rule = ruleName;
          container = finding.container or null;
        }
      ) null accept;
    in
    if entry != null then
      {
        by = "package";
        inherit (entry) reason;
      }
    else
      null;

  # The targets an entry of `scorecard.exceptions` can match, for each
  # subject of a finding. Any finding can name its namespace, an object,
  # and a container. The instance and its owner are known only where one
  # instance holds the finding. A library or package warning names no
  # container (`resolveWarnings`). `settingProblems` refuses an entry whose
  # targets no finding of its rules can have.
  targetsOf = {
    manifest = reachOrder;
    package = reachOrder;
    namespace = [
      "container"
      "object"
      "namespace"
    ];
    cluster = [
      "container"
      "object"
      "namespace"
    ];
    warning = [
      "object"
      "instance"
      "namespace"
      "owner"
    ];
  };

  # Run the rules of one subject and return their findings. `rules` is what
  # `rulesBySubject` returns, and `ctx` is what each rule's `appliesTo` and
  # `check` receive. `place` holds what the subject knows about where every
  # finding is: `namespace`, `instance` (the instance's name), `owner`, and
  # for a manifest rule the object's `kind` and `resource` name. A finding
  # gives the rest itself, as `namespace`, `kind`, `resource`, and
  # `container`. `resolve` receives every target the finding has, so an
  # entry of `scorecard.exceptions` can name the object of a cluster
  # finding as it names the object of a manifest finding.
  evaluate =
    {
      subject,
      rules,
      ctx,
      settings,
      place ? { },
      accept ? [ ],
      keepOff ? false,
    }:
    let
      fromPlace = f: k: if (place.${k} or null) != null then place.${k} else f.${k} or null;
      findingsOf =
        { name, rule }:
        map (
          f:
          let
            namespace = fromPlace f "namespace";
            kind = fromPlace f "kind";
            resource = fromPlace f "resource";
            instance = place.instance or null;
          in
          mkFinding {
            ruleName = name;
            resolved = resolve {
              inherit settings rule;
              ruleName = name;
              target = {
                inherit namespace;
                owner = place.owner or null;
                instance = if instance == null then null else "${namespace}/${instance}";
                object = if kind == null || resource == null then null else "${kind}/${resource}";
                container = f.container or null;
              };
              acceptance = packageAcceptance {
                inherit accept;
                ruleName = name;
                finding = f;
              };
            };
            level = subject;
            finding = f;
            namespaceName = namespace;
            instanceName = instance;
            resourceKind = kind;
            resourceName = resource;
            tags = rule.tags or [ ];
          }
        ) (if mayReport settings name && checkAppliesTo rule ctx then rule.check ctx else [ ]);
    in
    builtins.filter (f: keepOff || !(isOff f)) (
      builtins.concatMap findingsOf (rules.${subject} or [ ])
    );

  # Rules that Kix reports itself and that no rule set defines. They take
  # the same cluster settings as a rule in `scorecard.rules`.
  reservedRules.scorecard.unusedAcceptance = {
    description = "Every `accept` entry in a package matches a finding";
    level = "manifest";
    severity = registry.entries."scorecard.unusedAcceptance".level;
    acceptable = false;
    acceptableByCluster = false;
  };

  acceptFields = [
    "rule"
    "container"
    "reason"
  ];

in
rec {
  inherit
    flattenRules
    resolve
    matchPattern
    reservedRules
    ;

  # Return the rules of `rules`, a rule set such as `scorecard.rules`, as
  # `flattenRules` lists them, grouped by subject: `{ manifest = [ ... ];
  # package = [ ... ]; namespace = [ ... ]; cluster = [ ... ]; }`. The
  # evaluators take this set, so a cluster flattens its rules once.
  rulesBySubject = rules: lib.groupBy (r: r.rule.level) (flattenRules rules);

  # Return whether the cluster's `scorecard` options run the policy rules.
  # The levels and exceptions for library and package warnings apply
  # whatever this returns.
  enabled = settings: (settings.enable or false) && (settings.rules or { }) != { };

  evaluateManifestRules =
    {
      # The cluster's rules, as `rulesBySubject` returns them.
      rules,
      resource,
      instanceName,
      namespaceName,
      # The cluster's `scorecard` options, as `resolve` takes them.
      settings ? { },
      owner ? null,
      meta ? { },
      acceptedSecretSources ? null,
      # The cluster's `cluster.defaultLimits`.
      defaultLimits ? (import ./core/default-limits.nix).default,
      # The object's resolved availability level, its `replicasPerDomain`
      # (`{ count; reason; }`), its `surge` (`{ reason; }`), and the
      # cluster's `cluster.topology`. Each is null when unknown.
      availability ? null,
      replicasPerDomain ? null,
      surge ? null,
      topology ? null,
      # The checked `accept` entries of the call that built the object.
      accept ? [ ],
      # Keep the findings that the settings turn off, with a null
      # `severity`, for `reportUnusedAcceptances`.
      keepOff ? false,
    }:
    evaluate {
      subject = "manifest";
      inherit
        rules
        settings
        accept
        keepOff
        ;
      # Include package metadata so a cluster's own rule can read it.
      ctx = {
        inherit
          resource
          instanceName
          namespaceName
          meta
          acceptedSecretSources
          defaultLimits
          availability
          replicasPerDomain
          surge
          topology
          ;
      };
      place = {
        namespace = namespaceName;
        instance = instanceName;
        inherit owner;
        kind = resource.kind or null;
        resource = resource.metadata.name or null;
      };
    };

  evaluatePackageRules =
    {
      rules,
      resources,
      parts,
      config,
      meta,
      instanceName,
      namespaceName,
      settings ? { },
      owner ? null,
      # The resource objects behind `resources`, for rules that need a
      # resource's identity path or its declared dependencies.
      resourceObjects ? [ ],
      # Inputs for the architecture.annotationOwnerIsDependency rule.
      annotationDomainIndex ? { },
      resolvedDepTargets ? [ ],
      knownAnnotationDomains ? [ ],
      # The checked `accept` entries of every object of the instance. A
      # package rule's finding names no object, so any of them covers it.
      accept ? [ ],
      keepOff ? false,
    }:
    evaluate {
      subject = "package";
      inherit
        rules
        settings
        accept
        keepOff
        ;
      ctx = {
        inherit
          resources
          resourceObjects
          parts
          config
          meta
          instanceName
          namespaceName
          annotationDomainIndex
          resolvedDepTargets
          knownAnnotationDomains
          ;
      };
      place = {
        namespace = namespaceName;
        instance = instanceName;
        inherit owner;
      };
    };

  evaluateNamespaceRules =
    {
      rules,
      instances,
      resources,
      namespaceName,
      settings ? { },
      # Resource kinds that count as a network policy in this cluster,
      # including kinds emitted by the active network-policy-enforcer provider.
      networkPolicyKinds ? [ "NetworkPolicy" ],
    }:
    evaluate {
      subject = "namespace";
      inherit rules settings;
      # Without string context, a rule can key an attribute set by a
      # manifest field. Namespace and cluster rules read no context.
      ctx = {
        inherit
          instances
          namespaceName
          networkPolicyKinds
          ;
        resources = discardContextDeep resources;
      };
      place.namespace = namespaceName;
    };

  evaluateClusterRules =
    {
      rules,
      allInstances,
      allResources,
      clusterConfig ? { },
      settings ? { },
      # Map of "<namespace>/<name>" to `{ creatorNamed; }` for external names
      # declared with `kix.untrackedRef`, collected before string context is stripped.
      externalNames ? { },
      # Manifests the cluster processors derive, such as default-deny and
      # scrape network policies, which `allResources` does not hold.
      derivedResources ? [ ],
    }:
    evaluate {
      subject = "cluster";
      inherit rules settings;
      ctx = {
        inherit
          allInstances
          clusterConfig
          externalNames
          ;
        allResources = discardContextDeep allResources;
        derivedResources = discardContextDeep derivedResources;
      };
    };

  # Validate the `accept` argument of a builder call and return its entries
  # as `{ rule; container; reason; }`, with `container` null when the entry
  # names none.
  #
  # `subject` names the call in errors, such as "scope.mkDeployment for
  # Deployment 'web'". `clusterRules` is the cluster's `scorecard.rules`, which
  # may hold rules that are not built in.
  checkAcceptances =
    {
      failWith ? fail,
      subject,
      accept,
      clusterRules ? { },
      ruleDefaults ? { },
    }:
    let
      example = "accept = [ { rule = \"reliability.hasLivenessProbe\"; reason = \"...\"; } ];";
      quoted = names: lib.concatMapStringsSep ", " (n: "`${n}`") names;

      definitionIn =
        rules: name:
        let
          parts = lib.splitString "." name;
        in
        if builtins.length parts == 2 then
          rules.${builtins.elemAt parts 0}.${builtins.elemAt parts 1} or null
        else
          null;

      # Names an entry may use: every policy rule of the scorecard.
      scorecardNames = lib.unique (
        builtInNames
        ++ lib.concatLists (
          lib.mapAttrsToList (
            category: rules:
            lib.optionals (builtins.isAttrs rules) (map (n: "${category}.${n}") (builtins.attrNames rules))
          ) clusterRules
        )
      );

      checkRule =
        name:
        let
          entry = registry.entries.${name} or null;
          builtIn = definitionIn (builtInRules // reservedRules) name;
          own = definitionIn clusterRules name;
          definition = if builtIn != null then builtIn else own;
          level = builtInLevel { inherit ruleDefaults; } name definition;
          renamedTo = registry.renamed.${name} or null;
          near = registry.nearest scorecardNames name;
          scope = definition.level or null;
        in
        if entry == null && definition == null && registry.removed ? ${name} then
          failWith {
            inherit (registry.removed.${name}) id;
            fix = "Remove this `accept` entry. ${registry.removed.${name}.now}";
            message = "${subject}: `accept` names `${name}`, a scorecard rule that was removed.";
          }
        else if entry == null && definition == null then
          failWith {
            message = "${subject}: `accept` names unknown scorecard rule `${name}`.";
            fix =
              (
                if renamedTo != null then
                  "Replace `${name}` with `${renamedTo}`. "
                else if near != null then
                  "Did you mean `${near}`? "
                else
                  ""
              )
              + "Use a rule name from `kix check` or the \"Scorecard and rules\" reference page.";
          }
        else if entry != null && entry.class == "guard" then
          failWith {
            message = "${subject}: `accept` cannot suppress `${name}`. Validation and Pod Security checks report objects that would be rejected by Kubernetes, would do nothing, or break a rule Kix depends on, and no package or setting can waive one.";
            fix = "Remove this `accept` entry and fix the resource.";
          }
        else if lib.hasPrefix "library." name then
          failWith {
            message = "${subject}: `accept` cannot suppress `${name}`, which is a warning from the Kix library. Only scorecard rules can be accepted.";
            fix = "Remove this `accept` entry and address the warning if needed.";
          }
        else if !(definition.acceptable or true) then
          failWith {
            message = "${subject}: packages cannot accept `${name}`.";
            fix = "Remove this `accept` entry.";
          }
        else if level == "error" then
          failWith {
            message = "${subject}: `accept` cannot suppress `${name}` because its default severity is `error`. Packages can accept only `warning` and `info` scorecard rules.";
            fix = "Remove this `accept` entry and fix the resource. If the software requires this behavior, accept the finding in the cluster's `scorecard.exceptions` with `accept = true`.";
          }
        else if scope == "namespace" || scope == "cluster" then
          failWith {
            message = "${subject}: `accept` cannot suppress `${name}`, which checks a whole ${scope}. An `accept` entry applies only to rules that check one object or one package.";
            fix = "Remove this `accept` entry, or configure `${name}` in `scorecard.levels` (or `scorecard.exceptions` for a namespace) in the cluster definition.";
          }
        else
          name;

      checkEntry =
        entry:
        let
          unknown = builtins.attrNames (removeAttrs entry acceptFields);
          rule = entry.rule or null;
          reason = entry.reason or null;
          container = entry.container or null;
        in
        if !builtins.isAttrs entry then
          failWith {
            message = "${subject}: each `accept` entry must be an attribute set with `rule` and `reason`, got ${builtins.typeOf entry}.";
            fix = "Write `${example}`.";
          }
        else if unknown != [ ] then
          failWith {
            message = "${subject}: unknown field ${quoted unknown} in `accept` entry. Allowed fields are `rule`, `container`, and `reason`.";
            fix = "Remove ${quoted unknown}.";
          }
        else if !builtins.isString rule then
          failWith {
            message = "${subject}: an `accept` entry is missing a string `rule` name.";
            fix = "Set `rule = \"<name>\";` to the scorecard rule name from `kix check`, such as `reliability.hasLivenessProbe`.";
          }
        else if !builtins.isString reason || builtins.match "[[:space:]]*" reason != null then
          builtins.seq (checkRule rule) (failWith {
            message = "${subject}: the `accept` entry for `${rule}` must set `reason` to a string containing text, not an empty or whitespace-only string.";
            fix = "Set `reason = \"...\";` to explain why this finding cannot be fixed (for an upstream package, state the upstream behavior and version).";
          })
        else if container != null && !builtins.isString container then
          failWith {
            message = "${subject}: the `accept` entry for `${rule}` sets `container` to ${builtins.typeOf container}, expected a string.";
            fix = "Set `container` to a single container name, or omit `container` to cover all containers in the resource.";
          }
        else
          {
            rule = checkRule rule;
            inherit container reason;
          };
    in
    if !builtins.isList accept then
      failWith {
        message = "${subject}: `accept` must be a list of attribute sets, got ${builtins.typeOf accept}.";
        fix = "Write `${example}`.";
      }
    else
      let
        entries = map checkEntry accept;
        # Compare the entries as written, so that an entry the check above
        # refuses is reported for its own fault first.
        named = builtins.filter (
          e: builtins.isAttrs e && builtins.isString (e.rule or null) && builtins.isString (e.container or "")
        ) accept;
        key = e: [
          e.rule
          (e.container or null)
        ];
        repeated = lib.findFirst (e: lib.count (other: key other == key e) named > 1) null named;
      in
      if repeated == null then
        entries
      else
        builtins.deepSeq entries (failWith {
          message = "${subject}: `accept` has duplicate entries for `${repeated.rule}`${
            if repeated.container or null != null then
              " and container '${repeated.container}'"
            else
              " that name no container"
          }.";
          fix = "Remove the duplicate `accept` entry.";
        });

  # Return the findings of one instance that the cluster reports, and add
  # one `scorecard.unusedAcceptance` finding for each `accept` entry that
  # covers none.
  #
  # `objects` lists what the instance ships, as `{ kind; name; accept;
  # findings; }` with the object's checked `accept` entries and its
  # manifest-rule findings, which `evaluateManifestRules` returned with
  # `keepOff` set. An object that sets `absent = true` is one a chart's
  # `accept` names and the chart did not render. `packageFindings` are the
  # instance's package-rule findings, also with `keepOff` set. They name no
  # object, so an entry on any object of the instance covers them.
  #
  # An entry is used when the rule reported a finding it covers, whatever
  # the cluster's settings then did with that finding. An entry for a rule
  # that is off in this cluster is not reported, because the package cannot
  # know the cluster's settings. For the same reason an entry for a rule
  # that sets `dependsOnClusterSettings` is reported as unused only when
  # `reportEveryUnused` is set, as the evaluation of every package does.
  reportUnusedAcceptances =
    {
      objects,
      packageFindings ? [ ],
      # The cluster's rules, as `rulesBySubject` returns them.
      rules,
      instanceName,
      namespaceName,
      settings ? { },
      owner ? null,
      reportEveryUnused ? false,
    }:
    let
      definitions = builtins.listToAttrs (
        map (r: lib.nameValuePair r.name r.rule) (lib.concatLists (builtins.attrValues rules))
      );

      reportsUnused = name: reportEveryUnused || !(definitions.${name}.dependsOnClusterSettings or false);
      ruleRuns = name: definitions ? ${name} && mayReport settings name;

      usedBy = covers;

      unusedFor =
        o:
        builtins.concatMap (
          e:
          let
            resolved = resolve {
              inherit settings;
              ruleName = "scorecard.unusedAcceptance";
              rule = reservedRules.scorecard.unusedAcceptance;
              target = {
                namespace = namespaceName;
                inherit owner;
                instance = "${namespaceName}/${instanceName}";
                object = "${o.kind}/${o.name}";
                inherit (e) container;
              };
            };
          in
          lib.optional
            (
              ruleRuns e.rule
              && reportsUnused e.rule
              && !(builtins.any (usedBy e) (o.findings ++ packageFindings))
              && resolved.severity != null
            )
            {
              rule = "scorecard.unusedAcceptance";
              inherit (resolved) severity defaultSeverity;
              level = "manifest";
              namespace = namespaceName;
              instance = instanceName;
              inherit (o) kind;
              resource = o.name;
              inherit (e) container;
              message =
                if o.replaced or false then
                  "`accept` on `importChart` targets ${o.kind} '${o.name}' for ${e.rule}, but `replaceResource` replaced that chart resource, so this entry matched no finding. Move the `accept` entry to the replacement resource's builder call."
                else if o.absent or false then
                  "`accept` on `importChart` targets ${o.kind} '${o.name}' for ${e.rule}, but the chart rendered no resource with that kind and name. Remove the entry or fix its `<Kind>/<name>` key."
                else
                  "${o.kind} '${o.name}' accepts ${e.rule}${
                    lib.optionalString (e.container != null) " for container '${e.container}'"
                  }, but that rule reported no matching finding. Remove the unused `accept` entry.";
              tags = [ ];
            }
        ) o.accept;
    in
    builtins.filter (f: !(isOff f)) (builtins.concatMap (o: o.findings) objects ++ packageFindings)
    ++ builtins.concatMap unusedFor objects;

  # Return one `scorecard.unusedAcceptance` finding for each accepting entry
  # of `scorecard.exceptions` that matches nothing the cluster reported.
  # `findings` are every finding of the cluster, and `usedByWarnings` is
  # what `resolveWarnings` returned under that name. An entry is used when
  # it matches a finding or a warning, whichever entry won for it.
  unusedExceptions =
    {
      settings,
      findings,
      usedByWarnings ? [ ],
    }:
    let
      used = builtins.concatMap (f: f.exceptions or [ ]) findings ++ usedByWarnings;
      resolved = resolve {
        inherit settings;
        ruleName = "scorecard.unusedAcceptance";
        rule = reservedRules.scorecard.unusedAcceptance;
      };
    in
    lib.optionals (resolved.severity != null) (
      map
        (e: {
          rule = "scorecard.unusedAcceptance";
          inherit (resolved) severity defaultSeverity;
          level = "cluster";
          namespace = null;
          instance = null;
          kind = null;
          resource = null;
          container = null;
          message = "scorecard.exceptions ${describeException e} matched no reported finding. Remove this unused entry, or fix its `rule` and target fields.";
          tags = [ ];
        })
        (
          builtins.filter (e: wellFormed e && (e.accept or false) && !(builtins.elem e.index used)) (
            exceptionsOf settings
          )
        )
    );

  # Give each of the library's warnings the level the cluster's settings
  # set for it. `warnings` are records (`core/error.nix`), and `ownerOf`
  # returns the `meta.owner` of the package of an instance named
  # "<namespace>/<name>", or null. `packageWarnings` maps each warning name
  # the cluster's packages declare to its declaration, whose `level` is the
  # warning's built-in level.
  #
  # Return `{ warnings; errors; findings; usedExceptions; }`. `warnings`
  # holds the records at `warning`. `errors` holds the records raised to
  # `error`, which fail the build. `findings` holds the ones at `info` and
  # the accepted ones, in the form of a scorecard finding, for the scorecard
  # report. A warning that is off is in none of them. `usedExceptions` lists
  # the index of every accepting entry of `scorecard.exceptions` that
  # matches a warning that is not off.
  resolveWarnings =
    {
      settings,
      warnings,
      ownerOf ? (_: null),
      packageWarnings ? { },
    }:
    let
      settle =
        w:
        let
          parts = lib.splitString "/" (w.instance or "");
          ofInstance = builtins.length parts == 2;
          namespace = if ofInstance then builtins.elemAt parts 0 else w.object.namespace or null;
          resolved = resolve {
            inherit settings;
            ruleName = w.rule;
            rule.severity = (registry.entries.${w.rule} or packageWarnings.${w.rule} or { }).level or "warning";
            target = {
              inherit namespace;
              owner = if ofInstance then ownerOf w.instance else null;
              instance = w.instance or null;
              object = if w ? object then "${w.object.kind}/${w.object.name}" else null;
            };
          };
        in
        {
          record = w;
          inherit resolved;
          finding = {
            inherit (w) rule message;
            inherit (resolved) severity defaultSeverity;
            level = if ofInstance then "package" else "cluster";
            inherit namespace;
            instance = if ofInstance then builtins.elemAt parts 1 else null;
            kind = w.object.kind or null;
            resource = w.object.name or null;
            container = null;
            tags = [ ];
          }
          // lib.optionalAttrs (resolved.accepted != null) { inherit (resolved) accepted; };
        };
      settled = builtins.filter (s: s.resolved.severity != null) (map settle warnings);
      listed = builtins.filter (s: s.resolved.accepted == null) settled;
      at = level: builtins.filter (s: s.resolved.severity == level) listed;
    in
    {
      warnings = map (s: s.record) (at "warning");
      errors = map (s: s.record) (at "error");
      findings = map (s: s.finding) (
        builtins.filter (s: s.resolved.accepted != null) settled ++ at "info"
      );
      usedExceptions = builtins.concatMap (s: s.resolved.exceptions) settled;
    };

  # Return the rules and library warnings that `scorecard.levels` turns
  # off, as `{ rule; reason; }`.
  rulesOff =
    settings:
    lib.concatLists (
      lib.mapAttrsToList (
        rule: value:
        let
          setting = levelSetting value;
        in
        lib.optional (setting.level == "off") {
          inherit rule;
          inherit (setting) reason;
        }
      ) (settings.levels or { })
    );

  # Return the names of the scorecard rules that run: the cluster's rule set
  # without the rules that are off.
  rulesRun =
    settings:
    lib.subtractLists (map (r: r.rule) (rulesOff settings)) (
      map (r: r.name) (flattenRules (settings.rules or { }))
    );

  # Return what is wrong with `scorecard.levels` and `scorecard.exceptions`,
  # as error records. `settings` is the cluster's `scorecard` option set.
  # `packageWarnings` maps each warning name the cluster's packages declare
  # to its declaration. The settings may use those names as they use the
  # name of a library warning.
  settingProblems =
    {
      settings,
      packageWarnings ? { },
    }:
    let
      definitions = definitionsOf (settings.rules or { });
      guardNames = builtins.filter (n: registry.entries.${n}.class == "guard") registry.names;
      known = builtins.attrNames definitions ++ libraryNames ++ builtins.attrNames packageWarnings;
      definitionOf =
        name:
        definitions.${name} or {
          severity = (registry.entries.${name} or packageWarnings.${name}).level;
        };
      lowers =
        level: name: levelRank.${level} < levelRank.${builtInLevel settings name (definitionOf name)};
      blank = reason: !builtins.isString reason || builtins.match "[[:space:]]*" reason != null;
      quoted = lib.concatMapStringsSep ", " (n: "`${n}`");
      nix = lib.strings.escapeNixString;

      # A name of a removed rule gets its own record, with the id of that
      # change. `place` names the option, or the entry of
      # `scorecard.exceptions`, that holds `names`.
      unknown =
        option: place: names:
        let
          gone = builtins.filter (n: registry.removed ? ${n}) names;
        in
        unknownNames option place (lib.subtractLists gone names)
        ++ map (n: {
          inherit (registry.removed.${n}) id;
          fix = "Remove `${n}` from ${place}. ${registry.removed.${n}.now}";
          clusterOption = "scorecard.${option}";
          message = "In ${place}, `${n}` names a ${
            if lib.hasPrefix "library." n then "warning" else "rule"
          } that was removed.";
        }) gone;

      unknownNames =
        option: place: names:
        lib.optional (names != [ ]) {
          id = "K7580";
          clusterOption = "scorecard.${option}";
          message = "In ${place}, ${quoted names} ${
            if builtins.length names == 1 then "matches" else "match"
          } no rule in scorecard.rules or kix.rules, no library warning, and no warning declared by a package in this cluster.";
          fix =
            lib.concatMapStrings (n: "${n} ") (
              builtins.filter (n: n != null) (map (registry.suggest known) names)
            )
            + "Fix any typo in the rule name or pattern, remove the entry, or check CHANGELOG.md if an upgrade renamed or removed the rule.";
        };

      guarded =
        option: names:
        lib.optional (names != [ ]) {
          clusterOption = "scorecard.${option}";
          message = "scorecard.${option} cannot configure ${quoted names}. Validation checks (`validation.*`) and Pod Security checks (`podSecurity.*`) cannot be lowered, turned off, or accepted, and no setting changes them, because each reports an object that Kubernetes would reject, that would do nothing, or that breaks a rule Kix depends on.";
          fix = "Remove ${quoted names} from scorecard.${option} and fix the underlying resource.";
        };

      levels = lib.mapAttrs (_: levelSetting) (settings.levels or { });
      levelNames = builtins.attrNames levels;
      isGuard =
        n: builtins.elem n guardNames || (isPattern n && builtins.any (matchPattern n) guardNames);
      isKnown = n: builtins.elem n known;
      # A pattern in `levels` that would match a rule. One that matches
      # nothing is reported as an unknown name.
      isLevelPattern = n: isPattern n && builtins.any (matchPattern n) known;

      levelProblems =
        unknown "levels" "scorecard.levels" (
          builtins.filter (n: !(isKnown n) && !(isGuard n) && !(isLevelPattern n)) levelNames
        )
        ++ guarded "levels" (builtins.filter isGuard levelNames)
        ++ map (name: {
          clusterOption = "scorecard.levels";
          message = "scorecard.levels cannot use the wildcard pattern `${name}`. Keys in scorecard.levels must be exact rule or library warning names.";
          fix = "List each rule by its exact name in scorecard.levels, or add an entry to scorecard.exceptions with `rule = ${nix name};` and a target such as `namespace` or `owner`.";
        }) (builtins.filter (n: !(isKnown n) && !(isGuard n) && isLevelPattern n) levelNames)
        ++ builtins.concatMap (
          name:
          let
            s = levels.${name};
            form = "scorecard.levels.${nix name} = { level = ${nix s.level}; reason = \"...\"; };";
          in
          lib.optional
            (isKnown name && s.level != null && blank s.reason && (s.level == "off" || lowers s.level name))
            {
              clusterOption = "scorecard.levels";
              message =
                if s.level == "off" then
                  "scorecard.levels sets `${name}` to `off` without a non-empty `reason`."
                else
                  "scorecard.levels lowers `${name}` from its built-in level `${
                    builtInLevel settings name (definitionOf name)
                  }` to `${s.level}` without a non-empty `reason`.";
              fix =
                if s.level == "off" then
                  "Write `${form}` and explain in `reason` why this rule is turned off."
                else
                  "Write `${form}` and explain in `reason` why this rule's level is lowered.";
            }
        ) levelNames;

      exceptionProblems = builtins.concatMap (
        e:
        let
          here = "scorecard.exceptions ${describeException e}";
          problem = message: fix: {
            clusterOption = "scorecard.exceptions";
            message = "${here} ${message}";
            inherit fix;
          };
          level = e.level or null;
          accept = e.accept or false;
          matched = builtins.filter (matchPattern e.rule) known;
          malformed = t: (e.${t} or null) != null && !(lib.hasInfix "/" e.${t});
          patterned = builtins.filter (t: (e.${t} or null) != null && isPattern e.${t}) (
            lib.subtractLists patternTargets reachOrder
          );
          named = builtins.filter (t: (e.${t} or null) != null) reachOrder;
          # Library and package warnings are in no rule set.
          subjects = lib.unique (map (n: definitions.${n}.level or "warning") matched);
          reachable = builtins.any (s: lib.all (t: builtins.elem t targetsOf.${s}) named) subjects;
          findingsOf = {
            manifest = "manifest rules";
            package = "package rules";
            namespace = "namespace rules";
            cluster = "cluster rules";
            warning = "library and package warnings";
          };
        in
        if reachOf e == null then
          [
            (problem "must set at least one target field (`owner`, `namespace`, `instance`, `object`, or `container`)." "Add a target field to scope this exception, or move the rule to scorecard.levels to set its level for the whole cluster.")
          ]
        else if (level != null) == accept then
          [
            (problem (
              if accept then
                "sets both `level` and `accept = true`."
              else
                "sets neither `level` nor `accept = true`."
            ) "Set either `level` (to `info`, `warning`, or `error`) or `accept = true`.")
          ]
        else if matched == [ ] then
          if builtins.any (matchPattern e.rule) guardNames then
            guarded "exceptions" [ e.rule ]
          else
            unknown "exceptions" here [ e.rule ]
        else if level == "off" then
          [
            (problem "sets `level = \"off\"`, which is not allowed in scorecard.exceptions." "Use `accept = true` so `kix check` still counts the suppressed findings (and lists them under `-v`): `${
              exceptionText (
                removeAttrs e [
                  "level"
                  "index"
                ]
                // {
                  accept = true;
                }
              ) true
            }`. To turn a rule off across the whole cluster, set `level = \"off\"` in scorecard.levels.")
          ]
        else
          lib.optional (malformed "instance") (
            problem "sets `instance = \"${e.instance}\"`, which is not in the form `<namespace>/<name>`." "Write `instance` as `<namespace>/<name>` (for example, `ingress/ingress-nginx`), or set `namespace` to match a whole namespace."
          )
          ++ lib.optional (malformed "object") (
            problem "sets `object = \"${e.object}\"`, which is not in the form `<Kind>/<name>`." "Write `object` as `<Kind>/<name>` (for example, `Deployment/web`)."
          )
          ++ lib.optional (patterned != [ ]) (
            problem "uses a `*` wildcard in ${quoted patterned}. Only `rule`, `namespace`, and `owner` support `*` wildcards." "Use an exact name in ${quoted patterned}, or match by `namespace` or `owner` instead."
          )
          ++ lib.optional (!reachable) (
            problem "cannot match any finding: no matched rule or warning supports every target field set here. ${lib.concatMapStringsSep " " (s: "Valid target fields for ${findingsOf.${s}}: ${quoted (lib.reverseList targetsOf.${s})}.") subjects}" "Change this entry to use only valid target fields, or remove the entry."
            // {
              id = "K2638";
            }
          )
          ++ lib.optional (accept && builtins.all (n: !(clusterMayAccept (definitionOf n))) matched) (
            problem "accepts `${e.rule}`, which cannot be accepted." "Remove the entry, or set `level` instead of `accept = true`."
          )
          ++ lib.optional (blank (e.reason or null) && (accept || builtins.any (lowers level) matched)) (
            problem (
              if accept then
                "sets `accept = true` without a non-empty `reason`."
              else
                "lowers ${quoted (builtins.filter (lowers level) matched)} to `${level}` without a non-empty `reason`."
            ) "Add `reason = \"...\";` to explain why this exception is needed."
          )
      ) (exceptionsOf settings);
    in
    levelProblems ++ exceptionProblems;

  # Build the report written to `kix-scorecard.json`. `findings` and the
  # counts in `summary` hold only the findings that are not accepted. The
  # accepted ones are in the `accepted` list, and `summary.accepted` counts
  # them.
  buildScorecardReport =
    {
      findings,
      totalChecks ? builtins.length findings,
      rules ? [ ],
      rulesOff ? [ ],
    }:
    let
      listed = builtins.filter (f: !(isAccepted f)) findings;
      errors = builtins.filter (f: f.severity == "error") listed;
      warnings = builtins.filter (f: f.severity == "warning") listed;
      infos = builtins.filter (f: f.severity == "info") listed;
      # `exceptions` is for `unusedExceptions` only.
      public = f: removeAttrs f [ "exceptions" ];

      countByField =
        field: items:
        builtins.foldl' (
          acc: f:
          let
            # Discard string context from manifest fields before using them as
            # attribute names.
            value = f.${field} or null;
            key = if value == null then "unknown" else builtins.unsafeDiscardStringContext value;
          in
          acc // { ${key} = (acc.${key} or 0) + 1; }
        ) { } items;
    in
    {
      inherit rules rulesOff;
      findings = map public listed;
      accepted = map public (builtins.filter isAccepted findings);
      summary = {
        total = builtins.length listed;
        errors = builtins.length errors;
        warnings = builtins.length warnings;
        info = builtins.length infos;
        accepted = builtins.length findings - builtins.length listed;
        byNamespace = countByField "namespace" listed;
        byRule = countByField "rule" listed;
      };
    };

  # Return the error findings of `findings` as failed build assertions. Each
  # is an error record that names the finding's rule, its instance, and the
  # object at fault. A namespace finding names the Namespace. An accepted
  # finding is no error, and the scorecard report carries the others.
  #
  # The namespace of an instance's finding is the instance's, which a
  # cluster-scoped object does not have, so only a finding with no instance
  # gives the object a namespace.
  errorAssertions =
    findings:
    map (
      f:
      let
        owned = f.instance != null && f.namespace != null;
      in
      {
        assertion = false;
        inherit (f) rule message;
      }
      // lib.optionalAttrs owned { instance = "${f.namespace}/${f.instance}"; }
      // lib.optionalAttrs (f.kind != null && f.resource != null) {
        object = {
          inherit (f) kind;
          name = f.resource;
        }
        // lib.optionalAttrs (!owned && f.namespace != null) { inherit (f) namespace; };
      }
      // lib.optionalAttrs ((f.kind == null || f.resource == null) && f.namespace != null) {
        object = {
          kind = "Namespace";
          name = f.namespace;
        };
      }
      // lib.optionalAttrs (f ? id) { inherit (f) id; }
    ) (builtins.filter (f: f.severity == "error" && !(isAccepted f)) findings);
}
