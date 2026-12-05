{ lib }:

let
  inherit (import ./core/error.nix { inherit lib; }) fail;
  inherit (import ./core/util.nix { inherit lib; }) discardContextDeep;
  registry = import ./rules/registry.nix { inherit lib; };
  unsafe = import ./unsafe.nix { inherit lib; };
  builtInRules = import ./rules { inherit lib; };
  severityLevels = {
    "info" = 0;
    "warning" = 1;
    "error" = 2;
  };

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

  isValidSeverity = s: builtins.hasAttr s severityLevels;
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
      fail "scorecard rule '${ruleName}' has severity '${toString severity}'${source}, which is not one of: ${lib.concatStringsSep ", " (builtins.attrNames severityLevels)}.";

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
            builtins.seq (checkLevel name rule) {
              inherit name rule;
            }
          ) categoryRules
        else
          [ ]
      ) rules
    );

  severityRank = {
    info = 0;
    warning = 1;
    error = 2;
  };

  # Clamp `severity` to `maxSeverity` so scorecard rules can run by default
  # without failing the build unless the cluster sets `maxSeverity = "error"`.
  capSeverity =
    maxSeverity: severity:
    if severity == null || severityRank.${severity} <= severityRank.${maxSeverity} then
      severity
    else
      maxSeverity;

  # Return the severities that `ruleOverrides.byNamespace` and
  # `ruleOverrides.byOwner` give rule `ruleName` for one namespace and owner,
  # as `{ namespace; owner; }`, each null when no override matches.
  scopedSeverities =
    {
      ruleName,
      ruleOverrides ? { },
      namespaceName ? null,
      owner ? null,
    }:
    let
      nsSeverity =
        if namespaceName == null then
          null
        else
          let
            nsOverrides = ruleOverrides.byNamespace or { };
            matchingNs = lib.filterAttrs (pattern: _: matchPattern pattern namespaceName) nsOverrides;
            matchingRules = lib.concatLists (
              lib.mapAttrsToList (
                _: nsRules:
                lib.concatLists (
                  lib.mapAttrsToList (
                    rulePattern: override: if matchPattern rulePattern ruleName then [ override ] else [ ]
                  ) nsRules
                )
              ) matchingNs
            );
          in
          if matchingRules == [ ] then null else (builtins.head matchingRules).severity or null;

      ownerSeverity =
        if owner == null then
          null
        else
          let
            ownerOverrides = ruleOverrides.byOwner or { };
            matchingOwner = lib.filterAttrs (pattern: _: matchPattern pattern owner) ownerOverrides;
            matchingRules = lib.concatLists (
              lib.mapAttrsToList (
                _: ownerRules:
                lib.concatLists (
                  lib.mapAttrsToList (
                    rulePattern: override: if matchPattern rulePattern ruleName then [ override ] else [ ]
                  ) ownerRules
                )
              ) matchingOwner
            );
          in
          if matchingRules == [ ] then null else (builtins.head matchingRules).severity or null;

    in
    {
      namespace = nsSeverity;
      owner = ownerSeverity;
    };

  resolveEffectiveSeverity =
    {
      ruleName,
      rule,
      ruleDefaults ? { },
      ruleOverrides ? { },
      namespaceName ? null,
      owner ? null,
      maxSeverity ? "error",
    }:
    let
      baseSeverity = rule.severity or ruleDefaults.severity or "warning";

      scoped = scopedSeverities {
        inherit
          ruleName
          ruleOverrides
          namespaceName
          owner
          ;
      };
      nsSeverity = scoped.namespace;
      ownerSeverity = scoped.owner;

      byRuleMatch =
        let
          byRule = ruleOverrides.byRule or { };
        in
        byRule.${ruleName} or null;

      ruleDisabled = if byRuleMatch != null then !(byRuleMatch.enabled or true) else false;
      ruleSeverity = if byRuleMatch != null then byRuleMatch.severity or null else null;

      _severityChecks = builtins.seq (checkSeverity ruleName baseSeverity "") (
        builtins.seq (checkSeverity ruleName ruleSeverity " (via ruleOverrides.byRule)") (
          builtins.seq (checkSeverity ruleName ownerSeverity " (via ruleOverrides.byOwner)") (
            checkSeverity ruleName nsSeverity " (via ruleOverrides.byNamespace)"
          )
        )
      );
    in
    capSeverity maxSeverity (
      builtins.seq _severityChecks (
        if ruleDisabled then
          null
        else if ruleSeverity != null then
          ruleSeverity
        else if ownerSeverity != null then
          ownerSeverity
        else if nsSeverity != null then
          nsSeverity
        else
          baseSeverity
      )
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

  mkFinding =
    {
      ruleName,
      severity,
      level,
      finding,
      namespaceName ? null,
      instanceName ? null,
      resourceKind ? null,
      resourceName ? null,
      tags ? [ ],
      # The `meta.unsafe` grant that excuses the finding, or null.
      grant ? null,
    }:
    {
      rule = ruleName;
      # A finding marked `detail` backs up another finding of the same rule,
      # so it is reported as `info`, which `kix check` lists only with `-v`.
      severity = if finding.detail or false then "info" else severity;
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
    // lib.optionalAttrs (grant != null) { accepted = grantAcceptance grant; };

  isAccepted = f: f ? accepted;

  # Return true when the `accept` entry `entry` covers finding `f`. An entry
  # without a container covers every container of the object.
  covers =
    entry: f:
    !(isAccepted f)
    && f.rule == entry.rule
    && (entry.container == null || (f.container or null) == entry.container);

  # Rules that Kix reports itself and that no rule set defines. They take
  # the same overrides as a rule in `scorecard.rules`.
  reservedRules.scorecard.unusedAcceptance = {
    description = "Every `accept` entry in a package matches a finding";
    level = "manifest";
    severity = registry.entries."scorecard.unusedAcceptance".level;
    acceptable = false;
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
    resolveEffectiveSeverity
    matchPattern
    reservedRules
    ;

  evaluateManifestRules =
    {
      rules,
      resource,
      instanceName,
      namespaceName,
      ruleDefaults ? { },
      ruleOverrides ? { },
      maxSeverity ? "error",
      owner ? null,
      meta ? { },
      acceptedSecretSources ? null,
      # The cluster's `cluster.defaultLimits`.
      defaultLimits ? (import ./core/default-limits.nix).default,
    }:
    let
      manifestRules = builtins.filter (r: (r.rule.level or "") == "manifest") (flattenRules rules);
    in
    builtins.concatMap (
      { name, rule }:
      let
        severity = resolveEffectiveSeverity {
          inherit maxSeverity;
          ruleName = name;
          inherit
            rule
            ruleDefaults
            ruleOverrides
            namespaceName
            owner
            ;
        };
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
        applies = checkAppliesTo rule ctx;
        findings = if severity != null && applies then rule.check ctx else [ ];
      in
      map (
        f:
        mkFinding {
          ruleName = name;
          inherit severity;
          level = "manifest";
          finding = f;
          inherit namespaceName instanceName;
          resourceKind = resource.kind or null;
          resourceName = resource.metadata.name or null;
          tags = rule.tags or [ ];
          grant = heldGrant rule meta;
        }
      ) findings
    ) manifestRules;

  evaluatePackageRules =
    {
      rules,
      resources,
      parts,
      config,
      meta,
      instanceName,
      namespaceName,
      ruleDefaults ? { },
      ruleOverrides ? { },
      maxSeverity ? "error",
      owner ? null,
      # The resource objects behind `resources`, for rules that need a
      # resource's identity path or its declared dependencies.
      resourceObjects ? [ ],
      # Inputs for the architecture.annotationOwnerIsDependency rule.
      annotationDomainIndex ? { },
      resolvedDepTargets ? [ ],
      knownAnnotationDomains ? [ ],
    }:
    let
      packageRules = builtins.filter (r: (r.rule.level or "") == "package") (flattenRules rules);
    in
    builtins.concatMap (
      { name, rule }:
      let
        severity = resolveEffectiveSeverity {
          inherit maxSeverity;
          ruleName = name;
          inherit
            rule
            ruleDefaults
            ruleOverrides
            namespaceName
            owner
            ;
        };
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
        applies = checkAppliesTo rule ctx;
        findings = if severity != null && applies then rule.check ctx else [ ];
      in
      map (
        f:
        mkFinding {
          ruleName = name;
          inherit severity;
          level = "package";
          finding = f;
          inherit namespaceName instanceName;
          tags = rule.tags or [ ];
          grant = heldGrant rule meta;
        }
      ) findings
    ) packageRules;

  evaluateNamespaceRules =
    {
      rules,
      instances,
      resources,
      namespaceName,
      ruleDefaults ? { },
      ruleOverrides ? { },
      maxSeverity ? "error",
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
    builtins.concatMap (
      { name, rule }:
      let
        severity = resolveEffectiveSeverity {
          inherit maxSeverity;
          ruleName = name;
          inherit
            rule
            ruleDefaults
            ruleOverrides
            namespaceName
            ;
        };
        ctx = {
          inherit
            instances
            namespaceName
            networkPolicyKinds
            ;
          resources = plainResources;
        };
        applies = checkAppliesTo rule ctx;
        findings = if severity != null && applies then rule.check ctx else [ ];
      in
      map (
        f:
        mkFinding {
          ruleName = name;
          inherit severity;
          level = "namespace";
          finding = f;
          inherit namespaceName;
          tags = rule.tags or [ ];
        }
      ) findings
    ) nsRules;

  evaluateClusterRules =
    {
      rules,
      allInstances,
      allResources,
      clusterConfig ? { },
      ruleDefaults ? { },
      ruleOverrides ? { },
      maxSeverity ? "error",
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
    builtins.concatMap (
      { name, rule }:
      let
        severity = resolveEffectiveSeverity {
          inherit maxSeverity;
          ruleName = name;
          inherit rule ruleDefaults ruleOverrides;
        };
        ctx = {
          inherit
            allInstances
            clusterConfig
            externalNames
            ;
          allResources = plainAllResources;
          derivedResources = plainDerivedResources;
        };
        applies = checkAppliesTo rule ctx;
        findings = if severity != null && applies then rule.check ctx else [ ];
      in
      map (
        f:
        mkFinding {
          ruleName = name;
          inherit severity;
          level = "cluster";
          finding = f;
          tags = rule.tags or [ ];
          # Preserve an optional resource identity on cluster-level findings
          # so reports distinguish equal names in different namespaces.
          namespaceName = f.namespace or null;
          resourceName = f.resource or null;
        }
      ) findings
    ) clusterRules;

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
      example = "accept = [ { rule = \"reliability.hasProbes\"; reason = \"...\"; } ];";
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
          level =
            if entry != null then entry.level else definition.severity or ruleDefaults.severity or "warning";
          renamedTo = registry.renamed.${name} or null;
          near = registry.nearest scorecardNames name;
          scope = definition.level or null;
        in
        if entry == null && definition == null then
          failWith {
            message = "${subject}: `accept` names unknown scorecard rule `${name}`. Kix stopped evaluation.";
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
            fix = "Remove this `accept` entry, or configure the rule in `scorecard.ruleOverrides` in the cluster definition.";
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
            fix = "Set `rule = \"<name>\";` to the scorecard rule name from `kix check`, such as `reliability.hasProbes`.";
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

  # Mark the findings of one instance that its objects' `accept` entries
  # cover, and add one `scorecard.unusedAcceptance` finding for each entry
  # that covers none. Return every finding.
  #
  # `objects` lists what the instance ships, as `{ kind; name; accept;
  # findings; }` with the object's manifest-rule findings and its checked
  # `accept` entries. An object that sets `absent = true` is one a chart's
  # `accept` names and the chart did not render. `packageFindings` are the
  # instance's package-rule findings. They name no object, so an entry on any
  # object of the instance covers them.
  #
  # An entry for a rule that is off in this cluster covers nothing and is
  # not reported, because the package cannot know the cluster's settings.
  # For the same reason an entry for a rule that sets
  # `dependsOnClusterSettings` is reported as unused only when
  # `reportEveryUnused` is set, as the evaluation of every package does.
  #
  # A level that `ruleOverrides.byNamespace` or `ruleOverrides.byOwner` sets
  # for a rule is the cluster's decision for that namespace or owner. An
  # entry does not cover a finding of that rule there, and is not reported
  # as unused for it.
  applyAcceptances =
    {
      objects,
      packageFindings ? [ ],
      rules,
      instanceName,
      namespaceName,
      ruleDefaults ? { },
      ruleOverrides ? { },
      maxSeverity ? "error",
      owner ? null,
      reportEveryUnused ? false,
    }:
    let
      definitions = builtins.listToAttrs (map (r: lib.nameValuePair r.name r.rule) (flattenRules rules));

      levelSetForScope =
        name:
        let
          scoped = scopedSeverities {
            ruleName = name;
            inherit ruleOverrides namespaceName owner;
          };
        in
        (ruleOverrides.byRule.${name}.severity or null) == null
        && (scoped.namespace != null || scoped.owner != null);

      reportsUnused = name: reportEveryUnused || !(definitions.${name}.dependsOnClusterSettings or false);

      unusedSeverity = resolveEffectiveSeverity {
        inherit
          maxSeverity
          ruleDefaults
          ruleOverrides
          namespaceName
          owner
          ;
        ruleName = "scorecard.unusedAcceptance";
        rule = reservedRules.scorecard.unusedAcceptance;
      };

      ruleIsOn =
        let
          on = builtins.listToAttrs (
            map (r: {
              inherit (r) name;
              value =
                resolveEffectiveSeverity {
                  inherit maxSeverity;
                  ruleName = r.name;
                  inherit (r) rule;
                  inherit
                    ruleDefaults
                    ruleOverrides
                    namespaceName
                    owner
                    ;
                } != null;
            }) (flattenRules rules)
          );
        in
        name: on.${name} or false;

      entries = builtins.concatMap (o: o.accept) objects;

      mark =
        accept: f:
        let
          entry = lib.findFirst (e: covers e f) null accept;
        in
        if entry == null || levelSetForScope f.rule then
          f
        else
          f
          // {
            accepted = {
              by = "package";
              inherit (entry) reason;
            };
          };

      unusedFor =
        o:
        map
          (e: {
            rule = "scorecard.unusedAcceptance";
            severity = unusedSeverity;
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
          })
          (
            lib.optionals (unusedSeverity != null) (
              builtins.filter (
                e:
                ruleIsOn e.rule
                && reportsUnused e.rule
                && !(builtins.any (covers e) (o.findings ++ packageFindings))
              ) o.accept
            )
          );
    in
    builtins.concatMap (o: map (mark o.accept) o.findings) objects
    ++ map (mark entries) packageFindings
    ++ builtins.concatMap unusedFor objects;

  # Return the rules of `rules` that the cluster turned off, as `{ rule;
  # reason; }`. `reason` is null, because the setting that turns a rule off
  # takes none.
  rulesOff =
    {
      rules,
      ruleOverrides ? { },
    }:
    builtins.concatMap (
      r:
      lib.optional (!((ruleOverrides.byRule.${r.name} or { }).enabled or true)) {
        rule = r.name;
        reason = null;
      }
    ) (flattenRules rules ++ flattenRules reservedRules);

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
      findings = listed;
      accepted = builtins.filter isAccepted findings;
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
