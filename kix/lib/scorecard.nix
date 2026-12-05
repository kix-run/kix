{ lib }:

let
  inherit (import ./core/error.nix { inherit lib; }) fail;
  inherit (import ./core/util.nix { inherit lib; }) discardContextDeep;
  registry = import ./rules/registry.nix { inherit lib; };
  unsafe = import ./unsafe.nix { inherit lib; };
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
        message = "Conflicting entries in scorecard.exceptions match the same `${ruleName}` finding with equally specific targets: ${describeException first} sets `${resultOf first}`, and ${describeException other} sets `${resultOf other}`. Kix stopped the build.";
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
  # 2. `acceptance`, which is the package's `accept` entry or `meta.unsafe`
  #    grant for the finding, unless `scorecard.levels.<rule>` sets
  #    `honorPackageAcceptances = false`.
  # 3. `scorecard.levels.<rule>`.
  # 4. The rule's built-in level, capped at `scorecard.maxDefaultLevel`.
  #
  # `settings` holds the cluster's `scorecard` options: `levels`,
  # `exceptions`, `maxDefaultLevel`, and `ruleDefaults`. `rule` is the rule's
  # definition. `target` says where the finding is, as `{ namespace; owner;
  # instance; object; container; }`, each null or absent when the finding
  # names none. `instance` is "<namespace>/<name>" and `object` is
  # "<Kind>/<name>".
  #
  # Return `{ severity; defaultSeverity; accepted; exceptions; }`.
  # `severity` is the level without any acceptance, or null when the finding
  # is off. `accepted` is `{ by; reason; }` or null. `exceptions` lists the
  # index of every accepting entry of `scorecard.exceptions` that matches,
  # whichever entry won.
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
      capped = if levelRank.${defaultSeverity} <= levelRank.${cap} then defaultSeverity else cap;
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

  # Return the acceptance a `meta.unsafe` grant gives a finding.
  grantAcceptance = grant: {
    by = "grant";
    reason = "The package declares the meta.unsafe grant \"${grant}\", so it ${
      unsafe.registry.${grant}.description or "is exempt from this rule"
    }.";
  };

  # Return the grant that excuses `rule` for a package with `meta`, or null.
  heldGrant =
    rule: meta:
    if rule ? grant && builtins.elem rule.grant (meta.unsafe or [ ]) then rule.grant else null;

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
  # `ruleName`, or null: its `meta.unsafe` grant for the rule, or else the
  # first of its `accept` entries that covers the finding.
  packageAcceptance =
    {
      ruleName,
      rule,
      meta,
      accept,
      finding,
    }:
    let
      grant = heldGrant rule meta;
      entry = lib.findFirst (
        e:
        covers e {
          rule = ruleName;
          container = finding.container or null;
        }
      ) null accept;
    in
    if grant != null then
      grantAcceptance grant
    else if entry != null then
      {
        by = "package";
        inherit (entry) reason;
      }
    else
      null;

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

  evaluateManifestRules =
    {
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
      # The checked `accept` entries of the call that built the object.
      accept ? [ ],
      # Keep the findings that the settings turn off, with a null
      # `severity`, for `reportUnusedAcceptances`.
      keepOff ? false,
    }:
    let
      manifestRules = builtins.filter (r: (r.rule.level or "") == "manifest") (flattenRules rules);
    in
    builtins.filter (f: keepOff || !(isOff f)) (
      builtins.concatMap (
        { name, rule }:
        let
          # Include package metadata so a cluster's own rule can read it.
          ctx = {
            inherit
              resource
              instanceName
              namespaceName
              meta
              acceptedSecretSources
              defaultLimits
              ;
          };
          findings = if mayReport settings name && checkAppliesTo rule ctx then rule.check ctx else [ ];
        in
        map (
          f:
          mkFinding {
            ruleName = name;
            resolved = resolve {
              inherit settings rule;
              ruleName = name;
              target = {
                namespace = namespaceName;
                inherit owner;
                instance = "${namespaceName}/${instanceName}";
                object =
                  if resource ? kind && (resource.metadata.name or null) != null then
                    "${resource.kind}/${resource.metadata.name}"
                  else
                    null;
                container = f.container or null;
              };
              acceptance = packageAcceptance {
                inherit rule meta accept;
                ruleName = name;
                finding = f;
              };
            };
            level = "manifest";
            finding = f;
            inherit namespaceName instanceName;
            resourceKind = resource.kind or null;
            resourceName = resource.metadata.name or null;
            tags = rule.tags or [ ];
          }
        ) findings
      ) manifestRules
    );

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
    let
      packageRules = builtins.filter (r: (r.rule.level or "") == "package") (flattenRules rules);
    in
    builtins.filter (f: keepOff || !(isOff f)) (
      builtins.concatMap (
        { name, rule }:
        let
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
          findings = if mayReport settings name && checkAppliesTo rule ctx then rule.check ctx else [ ];
        in
        map (
          f:
          mkFinding {
            ruleName = name;
            resolved = resolve {
              inherit settings rule;
              ruleName = name;
              target = {
                namespace = namespaceName;
                inherit owner;
                instance = "${namespaceName}/${instanceName}";
                container = f.container or null;
              };
              acceptance = packageAcceptance {
                inherit rule meta accept;
                ruleName = name;
                finding = f;
              };
            };
            level = "package";
            finding = f;
            inherit namespaceName instanceName;
            tags = rule.tags or [ ];
          }
        ) findings
      ) packageRules
    );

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
    let
      nsRules = builtins.filter (r: (r.rule.level or "") == "namespace") (flattenRules rules);
      # Without string context, a rule can key an attribute set by a
      # manifest field. Namespace and cluster rules read no context.
      plainResources = discardContextDeep resources;
    in
    builtins.filter (f: !(isOff f)) (
      builtins.concatMap (
        { name, rule }:
        let
          ctx = {
            inherit
              instances
              namespaceName
              networkPolicyKinds
              ;
            resources = plainResources;
          };
          findings = if mayReport settings name && checkAppliesTo rule ctx then rule.check ctx else [ ];
        in
        map (
          f:
          mkFinding {
            ruleName = name;
            resolved = resolve {
              inherit settings rule;
              ruleName = name;
              target.namespace = namespaceName;
            };
            level = "namespace";
            finding = f;
            inherit namespaceName;
            tags = rule.tags or [ ];
          }
        ) findings
      ) nsRules
    );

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
    let
      clusterRules = builtins.filter (r: (r.rule.level or "") == "cluster") (flattenRules rules);
      plainAllResources = discardContextDeep allResources;
      plainDerivedResources = discardContextDeep derivedResources;
    in
    builtins.filter (f: !(isOff f)) (
      builtins.concatMap (
        { name, rule }:
        let
          ctx = {
            inherit
              allInstances
              clusterConfig
              externalNames
              ;
            allResources = plainAllResources;
            derivedResources = plainDerivedResources;
          };
          findings = if mayReport settings name && checkAppliesTo rule ctx then rule.check ctx else [ ];
        in
        map (
          f:
          mkFinding {
            ruleName = name;
            resolved = resolve {
              inherit settings rule;
              ruleName = name;
              target.namespace = f.namespace or null;
            };
            level = "cluster";
            finding = f;
            tags = rule.tags or [ ];
            # Preserve an optional resource identity on cluster-level findings
            # so reports distinguish equal names in different namespaces.
            namespaceName = f.namespace or null;
            resourceName = f.resource or null;
          }
        ) findings
      ) clusterRules
    );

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
        map (r: r.name) (flattenRules builtInRules)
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
        if entry == null && definition == null then
          failWith (
            {
              message = "${subject}: `accept` names unknown scorecard rule `${name}`. Kix stopped evaluation.";
              fix =
                (
                  if registry.isSplit name then
                    "${registry.renamedSentence name} Replace this entry with a separate `accept` entry for each new rule that reports a finding here, keeping `reason`. "
                  else if renamedTo != null then
                    "Replace `${name}` with `${renamedTo}`. "
                  else if near != null then
                    "Did you mean `${near}`? "
                  else
                    ""
                )
                + "Use a rule name from `kix check` or the \"Scorecard and rules\" reference page.";
            }
            // lib.optionalAttrs (registry.isSplit name) { id = "K1272"; }
          )
        else if entry != null && entry.class == "guard" then
          failWith {
            message = "${subject}: `accept` cannot suppress `${name}`. Validation and Pod Security checks report objects that would be rejected by Kubernetes, would do nothing, or break a rule Kix depends on, and no package or setting can waive one, so Kix stopped evaluation.";
            fix = "Remove this `accept` entry and fix the resource.";
          }
        else if lib.hasPrefix "library." name then
          failWith {
            message = "${subject}: `accept` cannot suppress `${name}`, which is a warning from the Kix library. Only scorecard rules can be accepted, so Kix stopped evaluation.";
            fix = "Remove this `accept` entry and address the warning if needed.";
          }
        else if !(definition.acceptable or true) then
          failWith {
            message = "${subject}: packages cannot accept `${name}`, so Kix stopped evaluation.";
            fix = "Remove this `accept` entry.";
          }
        else if level == "error" then
          failWith {
            message = "${subject}: `accept` cannot suppress `${name}` because its default severity is `error`. Packages can accept only `warning` and `info` scorecard rules, so Kix stopped evaluation.";
            fix =
              if definition.grant or null != null then
                "Remove this `accept` entry. Fix the resource, or add \"${definition.grant}\" to the package's `meta.unsafe` (with a comment explaining why) if the software requires it."
              else
                "Remove this `accept` entry and fix the resource.";
          }
        else if scope == "namespace" || scope == "cluster" then
          failWith {
            message = "${subject}: `accept` cannot suppress `${name}`, which checks a whole ${scope}. An `accept` entry applies only to rules that check one object or one package, so Kix stopped evaluation.";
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
            message = "${subject}: each `accept` entry must be an attribute set with `rule` and `reason`, got ${builtins.typeOf entry}. Kix stopped evaluation.";
            fix = "Write `${example}`.";
          }
        else if unknown != [ ] then
          failWith {
            message = "${subject}: unknown field ${quoted unknown} in `accept` entry. Allowed fields are `rule`, `container`, and `reason`, so Kix stopped evaluation.";
            fix = "Remove ${quoted unknown}.";
          }
        else if !builtins.isString rule then
          failWith {
            message = "${subject}: an `accept` entry is missing a string `rule` name. Kix stopped evaluation.";
            fix = "Set `rule = \"<name>\";` to the scorecard rule name from `kix check`, such as `reliability.hasLivenessProbe`.";
          }
        else if !builtins.isString reason || builtins.match "[[:space:]]*" reason != null then
          builtins.seq (checkRule rule) (failWith {
            message = "${subject}: the `accept` entry for `${rule}` must set `reason` to a string containing text, not an empty or whitespace-only string. Kix stopped evaluation.";
            fix = "Set `reason = \"...\";` to explain why this finding cannot be fixed (for an upstream package, state the upstream behavior and version).";
          })
        else if container != null && !builtins.isString container then
          failWith {
            message = "${subject}: the `accept` entry for `${rule}` sets `container` to ${builtins.typeOf container}, expected a string. Kix stopped evaluation.";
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
        message = "${subject}: `accept` must be a list of attribute sets, got ${builtins.typeOf accept}. Kix stopped evaluation.";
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
          }. Kix stopped evaluation.";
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
      rules,
      instanceName,
      namespaceName,
      settings ? { },
      owner ? null,
      reportEveryUnused ? false,
    }:
    let
      definitions = builtins.listToAttrs (map (r: lib.nameValuePair r.name r.rule) (flattenRules rules));

      reportsUnused = name: reportEveryUnused || !(definitions.${name}.dependsOnClusterSettings or false);
      ruleRuns = name: definitions ? ${name} && mayReport settings name;

      # A finding that a grant covers is the grant's, and no entry is used
      # by it.
      usedBy = e: f: covers e f && (f.accepted.by or null) != "grant";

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

      # A name that several rules replaced gets its own record, with the id
      # of that change. `place` names the option, or the entry of
      # `scorecard.exceptions`, that holds `names`.
      unknown =
        option: place: names:
        let
          split = builtins.filter registry.isSplit names;
        in
        unknownNames option place (lib.subtractLists split names)
        ++ lib.optional (split != [ ]) {
          id = "K1272";
          clusterOption = "scorecard.${option}";
          message = "In ${place}, ${quoted split} ${
            if builtins.length split == 1 then "was" else "were"
          } split into separate rules. Kix stopped the build.";
          fix =
            lib.concatMapStrings (n: "${registry.renamedSentence n} ") split
            + (
              if option == "levels" then
                "Replace each old rule in scorecard.levels with the new rules, using the same setting."
              else
                "Replace each old rule in scorecard.exceptions with entries for the new rules you want to match."
            );
        };

      unknownNames =
        option: place: names:
        lib.optional (names != [ ]) {
          id = "K7580";
          clusterOption = "scorecard.${option}";
          message = "In ${place}, ${quoted names} ${
            if builtins.length names == 1 then "matches" else "match"
          } no rule in scorecard.rules or kix.rules, no library warning, and no warning declared by a package in this cluster. Kix stopped the build.";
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
          message = "scorecard.${option} cannot configure ${quoted names}. Validation checks (`validation.*`) and Pod Security checks (`podSecurity.*`) cannot be lowered, turned off, or accepted, and no setting changes them, because each reports an object that Kubernetes would reject, that would do nothing, or that breaks a rule Kix depends on. Kix stopped the build.";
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
          message = "scorecard.levels cannot use the wildcard pattern `${name}`. Keys in scorecard.levels must be exact rule or library warning names. Kix stopped the build.";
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
                  "scorecard.levels sets `${name}` to `off` without a non-empty `reason`. Kix stopped the build."
                else
                  "scorecard.levels lowers `${name}` from its built-in level `${
                    builtInLevel settings name (definitionOf name)
                  }` to `${s.level}` without a non-empty `reason`. Kix stopped the build.";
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
            message = "${here} ${message} Kix stopped the build.";
            inherit fix;
          };
          level = e.level or null;
          accept = e.accept or false;
          matched = builtins.filter (matchPattern e.rule) known;
          malformed = t: (e.${t} or null) != null && !(lib.hasInfix "/" e.${t});
          patterned = builtins.filter (t: (e.${t} or null) != null && isPattern e.${t}) (
            lib.subtractLists patternTargets reachOrder
          );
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

  # Return one error record for each removed option that `settings`, the
  # cluster's `scorecard` option set, still sets: `ruleOverrides` and
  # `maxSeverity`. The fix shows the cluster's own settings in the form of
  # the options that replaced them, and says where the new form gives
  # another result than the old one did.
  removedOptionProblems =
    settings:
    let
      id = "K1113";
      overrides = settings.ruleOverrides or null;
      oldCap = settings.maxSeverity or null;
      definitions = definitionsOf (settings.rules or { });
      known = builtins.attrNames definitions;
      builtIn = name: builtInLevel settings name definitions.${name};
      validLevel = s: builtins.isString s && isValidSeverity s;
      lowers = level: name: levelRank.${level} < levelRank.${builtIn name};
      section = name: if builtins.isAttrs (overrides.${name} or null) then overrides.${name} else { };
      nix = lib.strings.escapeNixString;
      quoted = lib.concatMapStringsSep ", " (n: "`${n}`");
      present = builtins.filter (e: e != null);

      # Give the setting of each earlier rule name in `rules` to the names
      # that replaced it, so the rewritten settings name current rules. A
      # setting that names a current rule itself wins.
      currentNames =
        rules:
        let
          old = builtins.filter (n: registry.newNames n != [ ]) (builtins.attrNames rules);
        in
        builtins.foldl' (acc: name: acc // lib.genAttrs (registry.newNames name) (_: rules.${name})) { } old
        // removeAttrs rules old;
      renamedIn = rules: builtins.filter (n: registry.newNames n != [ ]) (builtins.attrNames rules);
      oldNames = lib.unique (
        renamedIn (section "byRule")
        ++
          builtins.concatMap
            (
              name:
              builtins.concatMap (rules: lib.optionals (builtins.isAttrs rules) (renamedIn rules)) (
                builtins.attrValues (section name)
              )
            )
            [
              "byNamespace"
              "byOwner"
            ]
      );
      capBefore = if validLevel oldCap then oldCap else "warning";
      aboveCap = level: levelRank.${level} > levelRank.${capBefore};

      # Say how to keep the result of a level that the old cap lowered, for
      # the rules `names` that the setting matches. The capped default
      # already is that result for a rule built in at the cap or above.
      keepUnderCap =
        names:
        if names != [ ] && builtins.all (n: levelRank.${builtIn n} >= levelRank.${capBefore}) names then
          "remove"
        else if builtins.any (lowers capBefore) names then
          "reason"
        else
          "write";

      # Each `byRule` entry as `{ name; result; line; reason; }`, or null
      # for an entry that sets nothing. `result` is a level or `off`.
      ofRule =
        name: o:
        let
          severity = o.severity or null;
          off = builtins.isAttrs o && !(o.enabled or true);
          needsReason = builtins.elem name known && lowers severity name;
        in
        if off then
          {
            inherit name;
            result = "off";
            what = name;
            matched = [ ];
            line = "scorecard.levels.${nix name} = { level = \"off\"; reason = \"...\"; };";
            reason = true;
          }
        else if validLevel severity then
          {
            inherit name;
            result = severity;
            what = name;
            matched = lib.optional (builtins.elem name known) name;
            line =
              if needsReason then
                "scorecard.levels.${nix name} = { level = ${nix severity}; reason = \"...\"; };"
              else
                "scorecard.levels.${nix name} = ${nix severity};";
            reason = needsReason;
          }
        else
          null;

      # Each `byNamespace` or `byOwner` entry as `{ target; pattern; rule;
      # result; line; reason; }`.
      ofTarget =
        target: pattern: rules:
        lib.mapAttrsToList (
          rule: o:
          let
            severity = o.severity or null;
            matched = builtins.filter (matchPattern rule) known;
            needsReason = builtins.any (lowers severity) matched;
          in
          if validLevel severity then
            {
              inherit
                target
                pattern
                rule
                matched
                ;
              result = severity;
              what = "${rule} (${target} ${pattern})";
              line = "  ${exceptionText {
                  inherit rule;
                  ${target} = pattern;
                  level = severity;
                } needsReason}";
              reason = needsReason;
            }
          else
            null
        ) (if builtins.isAttrs rules then currentNames rules else { });

      levelEntries = present (lib.mapAttrsToList ofRule (currentNames (section "byRule")));
      ofSection =
        target: name: present (lib.concatLists (lib.mapAttrsToList (ofTarget target) (section name)));
      namespaceEntries = ofSection "namespace" "byNamespace";
      ownerEntries = ofSection "owner" "byOwner";
      exceptionEntries = namespaceEntries ++ ownerEntries;
      entries = levelEntries ++ exceptionEntries;
      rewritten = lib.concatMapStringsSep "\n" (line: "  ${line}") (
        map (e: e.line) levelEntries
        ++ lib.optionals (exceptionEntries != [ ]) (
          [ "scorecard.exceptions = [" ] ++ map (e: e.line) exceptionEntries ++ [ "];" ]
        )
      );

      # The settings whose level the old cap lowered, by what keeps the
      # earlier result.
      raised = builtins.filter (e: e.result != "off" && aboveCap e.result) entries;
      raisedBy = kind: map (e: e.what) (builtins.filter (e: keepUnderCap e.matched == kind) raised);
      keepAdvice = lib.concatStringsSep ", and " (
        lib.optional (
          raisedBy "remove" != [ ]
        ) "remove the setting for ${lib.concatStringsSep ", " (raisedBy "remove")}"
        ++ lib.optional (
          raisedBy "write" != [ ]
        ) "set ${lib.concatStringsSep ", " (raisedBy "write")} to \"${capBefore}\""
        ++ lib.optional (
          raisedBy "reason" != [ ]
        ) "set ${lib.concatStringsSep ", " (raisedBy "reason")} to \"${capBefore}\" with a `reason`"
      );

      # A byNamespace or byOwner entry left a finding that a `meta.unsafe`
      # grant covers accepted. The entry of `scorecard.exceptions` does not.
      grantRules = lib.unique (
        builtins.concatMap (
          e: builtins.filter (n: (definitions.${n}.grant or null) != null) e.matched
        ) exceptionEntries
      );

      # A pattern such as `*` matched no library warning under
      # `ruleOverrides`, and matches them all now. A warning is built in at
      # `warning`, so only another level changes what is reported.
      reachesLibrary = builtins.filter (
        e: e.result != "warning" && builtins.any (matchPattern e.rule) libraryNames
      ) exceptionEntries;
      groupsOf = e: lib.unique (map (n: "${builtins.head (lib.splitString "." n)}.*") e.matched);

      # Two target patterns overlap when some name matches both.
      overlap = a: b: matchPattern a b || matchPattern b a;
      shareRule = a: b: builtins.any (n: builtins.elem n b.matched) a.matched;
      pairs =
        list: lib.concatLists (lib.imap0 (i: a: map (b: { inherit a b; }) (lib.drop (i + 1) list)) list);

      # A byRule setting used to win over a byNamespace or byOwner entry.
      underByRule = builtins.concatMap (
        e:
        let
          hidden = builtins.filter (l: matchPattern e.rule l.name && e.result != l.result) levelEntries;
        in
        lib.optional (hidden != [ ]) "${e.what} for ${lib.concatMapStringsSep ", " (l: l.name) hidden}"
      ) exceptionEntries;

      # A byOwner entry used to win over a byNamespace entry.
      ownerOverNamespace = builtins.concatMap (
        o:
        map (n: "${n.what} over ${o.what}") (
          builtins.filter (n: shareRule n o && n.result != o.result) namespaceEntries
        )
      ) ownerEntries;

      # Of two keys of one section that matched, the first in attribute
      # order used to win. The entries are in that order.
      clashes = builtins.filter (
        p: overlap p.a.pattern p.b.pattern && p.a.result != p.b.result && shareRule p.a p.b
      ) (pairs namespaceEntries ++ pairs ownerEntries);
      exactWins = p: isPattern p.a.rule != isPattern p.b.rule;
      # The pattern is first in attribute order wherever both keys are under
      # one namespace or owner, so there the exact name is the second.
      exactNowWins = map (p: "${p.b.what} over ${p.a.what}") (
        builtins.filter (p: exactWins p && isPattern p.a.rule) clashes
      );
      nowConflict = map (p: "${p.a.what} and ${p.b.what}") (builtins.filter (p: !(exactWins p)) clashes);

      notes =
        lib.optional (oldNames != [ ]) (
          lib.concatMapStringsSep " " registry.renamedSentence oldNames
          + " The settings above use the new names."
        )
        ++
          lib.optional (builtins.any (e: e.reason) entries)
            "Replace each \"...\" with your reason (required whenever you turn a rule off or lower its level)."
        ++
          lib.optional (raised != [ ])
            "Previously, scorecard.maxSeverity (\"${capBefore}\"${
              lib.optionalString (!(validLevel oldCap)) ", the default"
            }) capped ${
              lib.concatStringsSep ", " (map (e: e.what) raised)
            } at `${capBefore}`. Levels set in scorecard.levels or scorecard.exceptions are no longer capped${
              lib.optionalString (builtins.any (
                e: e.result == "error"
              ) raised) ", so `error` now fails the build when the rule reports a finding"
            }. To keep the previous behavior, ${keepAdvice}."
        ++
          lib.optional (grantRules != [ ])
            "Previously, byNamespace and byOwner kept findings accepted when a package's `meta.unsafe` grant covered them. A `level` entry in scorecard.exceptions now overrides `meta.unsafe` grants for ${quoted grantRules}, reporting those findings (and failing the build at `error`). To keep a grant-covered finding accepted, add a narrower exception with `accept = true`, such as `{ rule = ${nix (builtins.head grantRules)}; instance = \"<namespace>/<name>\"; accept = true; reason = \"...\"; }`."
        ++ map (
          e:
          "Previously, `${e.rule}` in ${
            if e.target == "namespace" then "byNamespace" else "byOwner"
          } matched only scorecard rules. In scorecard.exceptions, `rule = ${nix e.rule};` also matches `library.*` warnings for ${e.target} ${e.pattern}, so ${
            if e.result == "error" then
              "any matching library warning now fails the build"
            else
              "`kix build`, `kix plan`, `kix diff`, and `kix deploy` stop printing them (use `kix check -v` to list them)"
          }. To match scorecard rules only, replace `${e.rule}` with separate entries for ${quoted (groupsOf e)}."
        ) reachesLibrary
        ++
          lib.optional (underByRule != [ ])
            "Previously, byRule overrode byNamespace and byOwner. Now scorecard.exceptions overrides scorecard.levels, so these scoped entries now take effect: ${lib.concatStringsSep "; " underByRule}."
        ++
          lib.optional (ownerOverNamespace != [ ])
            "Previously, byOwner overrode byNamespace. Now `namespace` overrides `owner` when both match: ${lib.concatStringsSep ", " ownerOverNamespace}."
        ++
          lib.optional (exactNowWins != [ ])
            "Previously, the first matching key in Nix attribute order won (`*` sorts before letters and digits), so a `*` pattern beat an exact rule name. Now the exact rule name wins: ${lib.concatStringsSep ", " exactNowWins}."
        ++
          lib.optional (nowConflict != [ ])
            "Previously, the first matching key in Nix attribute order won. Now two entries with equally specific targets and different levels fail the build when both match the same finding. Remove one entry from each pair, or give one a narrower target: ${lib.concatStringsSep ", " nowConflict}."
        ++ [ "See [${id}] in CHANGELOG.md for full migration details." ];
    in
    lib.optional (overrides != null && overrides != { }) {
      inherit id;
      clusterOption = "scorecard.ruleOverrides";
      message = "scorecard.ruleOverrides was replaced by scorecard.levels and scorecard.exceptions. Kix stopped the build.";
      fix =
        (
          if entries == [ ] then
            "Remove scorecard.ruleOverrides. Use `scorecard.levels.\"<rule>\" = \"<level>\";` for cluster-wide rule levels, and `scorecard.exceptions` for scoped overrides."
          else
            "Remove scorecard.ruleOverrides and write:\n${rewritten}"
        )
        + "\n"
        + lib.concatStringsSep "\n" notes;
    }
    ++ lib.optional (oldCap != null) {
      inherit id;
      clusterOption = "scorecard.maxSeverity";
      message = "scorecard.maxSeverity was replaced by scorecard.maxDefaultLevel. Kix stopped the build.";
      fix = "Remove scorecard.maxSeverity and write:\n  scorecard.maxDefaultLevel = ${
        if builtins.isString oldCap then nix oldCap else "\"<level>\""
      };\nscorecard.maxDefaultLevel caps only built-in rule and library warning levels; levels set in scorecard.levels or scorecard.exceptions apply directly.${
        lib.optionalString (oldCap == "info")
          "\nPreviously, scorecard.maxSeverity did not affect library warnings. Setting `maxDefaultLevel = \"info\"` lowers them to `info` too, so `kix build`, `kix plan`, `kix diff`, and `kix deploy` stop printing them (use `kix check -v` to list them). To keep a warning visible, set its level explicitly, such as `scorecard.levels.\"library.noDnsInstance\" = \"warning\";`."
      }\nSee [${id}] in CHANGELOG.md for full migration details.";
    };

  # Build the report written to `kix-scorecard.json`. `findings` and the
  # counts in `summary` hold only the findings that are not accepted. The
  # accepted ones are in the `accepted` list, and `summary.accepted` counts
  # them.
  buildScorecardReport =
    {
      findings,
      totalChecks ? builtins.length findings,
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
      inherit rulesOff;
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

  # Turn findings into the instance's warnings and build assertions. An
  # accepted finding becomes neither.
  scorecardToWarnings =
    allFindings:
    let
      findings = builtins.filter (f: !(isAccepted f)) allFindings;
      errors = builtins.filter (f: f.severity == "error") findings;
      nonErrors = builtins.filter (f: f.severity != "error") findings;
      text =
        f:
        let
          loc = lib.concatStringsSep "/" (
            builtins.filter (x: x != null) [
              f.namespace
              f.instance
              f.resource
            ]
          );
        in
        "[scorecard:${f.rule}] ${loc}: ${f.message}";
    in
    {
      # An error record prints its id first, so a warning does the same.
      warnings = map (f: lib.optionalString (f ? id) "[${f.id}] " + text f) nonErrors;
      assertions = map (
        f:
        {
          assertion = false;
          message = text f;
        }
        // lib.optionalAttrs (f ? id) { inherit (f) id; }
      ) errors;
    };
}
