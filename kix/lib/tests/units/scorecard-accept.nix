# Tests for the `accept` argument of the builders and of `importChart`:
# which entries the build refuses, how an accepted finding is marked and
# counted, what an unused entry reports, and how a `meta.unsafe` grant
# marks the findings it covers.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  mkCluster,
  manifests,
  containerBase,
  ...
}:

let
  rules = import ../../rules { inherit lib; };
  probe.exec.command = [ "true" ];

  # A Deployment with two containers that have a readiness probe and no
  # liveness probe, so each container has one `reliability.hasLivenessProbe`
  # finding.
  web =
    {
      accept ? null,
      containers ? [
        "web"
        "sidecar"
      ],
      securityContext ? { },
      resources ? containerBase.resources,
      podSpec ? { },
      extraParts ? _: { },
      meta ? { },
    }:
    {
      meta = {
        version = "test";
      }
      // meta;
      build =
        { self, scope, ... }:
        {
          deployment = scope.mkDeployment (
            {
              name = "web";
              spec = {
                selector.matchLabels.app = "web";
                template.spec = podSpec // {
                  containers = map (
                    name:
                    containerBase
                    // {
                      inherit name securityContext resources;
                      image = "example.test/web:1";
                      readinessProbe = probe;
                    }
                  ) containers;
                };
              };
            }
            // lib.optionalAttrs (accept != null) { inherit accept; }
          );
          root = self.deployment;
        }
        // extraParts scope;
    };

  clusterOf =
    extra: package:
    mkCluster [
      {
        scorecard.enable = true;
        instances.a.web.package = package;
      }
      extra
    ];

  reportOf = package: (clusterOf { } package).scorecardReport;

  ofRule = rule: findings: builtins.filter (f: f.rule == rule) findings;
  accepted = builtins.filter (f: f ? accepted);
  listed = builtins.filter (f: !(f ? accepted));

  probes = "reliability.hasLivenessProbe";
  reason = "web v1 serves no health endpoint.";

  builds =
    accept:
    (builtins.tryEval (
      builtins.deepSeq (manifests (
        clusterOf { } (web {
          inherit accept;
        })
      )) true
    )).success;

  scorecard = import ../../scorecard.nix { inherit lib; };

  # The error `accept` is refused with, as `{ message; fix; }`, or null
  # when the entries pass. Reading the error as data lets a test check its
  # text.
  refusal =
    accept:
    let
      result = scorecard.checkAcceptances {
        failWith = failure: { refused = failure; };
        subject = "scope.mkDeployment for Deployment 'web'";
        inherit accept;
      };
      refused = builtins.filter (e: e ? refused || (e.rule or { }) ? refused) (
        if builtins.isList result then result else [ result ]
      );
    in
    if refused == [ ] then
      null
    else
      (builtins.head refused).refused or (builtins.head refused).rule.refused;

  # True when the build of a Deployment with `accept` fails, and the error
  # holds every string in `needles`.
  refuses =
    needles: accept:
    let
      r = refusal accept;
      text = "${r.message} ${r.fix}";
    in
    !(builds accept)
    && (
      r != null && builtins.all (n: lib.hasInfix n text) needles
      || throw "expected ${builtins.toJSON needles} in: ${builtins.toJSON r}"
    );

  stubHelm = import ../../helm.nix {
    inherit lib;
    readRender = _: [
      {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata.name = "chart-web";
        spec = {
          selector.matchLabels.app = "chart-web";
          template = {
            metadata.labels.app = "chart-web";
            spec.containers = [
              (
                containerBase
                // {
                  name = "app";
                  image = "example.test/web:1";
                  readinessProbe = probe;
                }
              )
            ];
          };
        };
      }
    ];
  };

  chartPackage = accept: {
    meta.version = "test";
    build =
      { scope, ... }:
      let
        resources = stubHelm.importChart {
          inherit scope accept;
          chart = "/nix/store/00000000000000000000000000000000-chart";
          releaseName = "stub";
        };
      in
      resources.mkParts { root = resources.get "Deployment" "chart-web"; };
  };

  # One package per grant that breaks the grant's rule once.
  grantCases = {
    "run-as-root" = {
      rule = "security.nonRoot";
      package =
        meta:
        web {
          inherit meta;
          containers = [ "web" ];
          securityContext.runAsUser = 0;
        };
    };
    "privileged" = {
      rule = "security.noPrivileged";
      package =
        meta:
        web {
          inherit meta;
          containers = [ "web" ];
          securityContext = {
            privileged = true;
            runAsNonRoot = true;
          };
        };
    };
    "host-network" = {
      rule = "security.noHostNetwork";
      package =
        meta:
        web {
          inherit meta;
          containers = [ "web" ];
          securityContext.runAsNonRoot = true;
          podSpec.hostNetwork = true;
        };
    };
    "cluster-admin" = {
      rule = "security.noClusterAdmin";
      package =
        meta:
        web {
          inherit meta;
          containers = [ "web" ];
          securityContext.runAsNonRoot = true;
          extraParts = scope: {
            binding = scope.mkClusterResource {
              apiVersion = "rbac.authorization.k8s.io/v1";
              kind = "ClusterRoleBinding";
              name = "web-admin";
              extra = {
                roleRef = {
                  apiGroup = "rbac.authorization.k8s.io";
                  kind = "ClusterRole";
                  name = "cluster-admin";
                };
                subjects = [ ];
              };
            };
          };
        };
    };
  };

  strict = {
    scorecard.maxDefaultLevel = "error";
  };

  # True when the package that breaks the rule of `grant` fails the build
  # without the grant, and with it builds with one finding of the rule,
  # accepted by the grant and counted as accepted.
  grantAccepts =
    grant:
    let
      case = grantCases.${grant};
      without = clusterOf strict (case.package { });
      cluster = clusterOf strict (case.package { unsafe = [ grant ]; });
      report = cluster.scorecardReport;
      found = ofRule case.rule report.accepted;
    in
    (
      !(builtins.tryEval (builtins.deepSeq (manifests without) true)).success
      && builtins.deepSeq (manifests cluster) true
      && builtins.length found == 1
      && ofRule case.rule report.findings == [ ]
      && (builtins.head found).accepted.by == "grant"
      && lib.hasInfix "meta.unsafe grant \"${grant}\"" (builtins.head found).accepted.reason
      && (builtins.head found).severity == "error"
      && report.summary.errors == 0
      && report.summary.accepted == 1
    )
    || throw "grant ${grant}: ${builtins.toJSON found}";
in
{
  # An entry marks every finding of its rule on the object, the report
  # counts them apart from the listed ones, and they raise no warning.
  scorecard-accept-marks-and-counts =
    let
      plain = reportOf (web { });
      report = reportOf (web {
        accept = [
          {
            rule = probes;
            inherit reason;
          }
        ];
      });
      marked = ofRule probes report.accepted;
      cluster = clusterOf { } (web {
        accept = [
          {
            rule = probes;
            inherit reason;
          }
        ];
      });
      warnings = cluster.instances.a.web._diagnostics.warnings;
    in
    (
      builtins.length (ofRule probes plain.findings) == 2
      && plain.summary.accepted == 0
      && plain.accepted == [ ]
      && accepted report.findings == [ ]
      && listed report.accepted == [ ]
      && builtins.length marked == 2
      && listed (ofRule probes report.findings) == [ ]
      && builtins.all (
        f:
        f.accepted == {
          by = "package";
          inherit reason;
        }
        && f.severity == "warning"
        && f.kind == "Deployment"
        && f.resource == "web"
      ) marked
      && report.summary.accepted == 2
      && report.summary.warnings == plain.summary.warnings - 2
      && report.summary.total == plain.summary.total - 2
      && !(report.summary.byRule ? ${probes})
      && ofRule "scorecard.unusedAcceptance" report.findings == [ ]
      && !(builtins.any (w: lib.hasInfix probes (w.message or w)) warnings)
    )
    || throw "accepted: ${builtins.toJSON report}";

  # An entry that names a container covers only that container.
  scorecard-accept-covers-one-container =
    let
      report = reportOf (web {
        accept = [
          {
            rule = probes;
            container = "sidecar";
            inherit reason;
          }
        ];
      });
    in
    (
      map (f: f.container) (ofRule probes report.accepted) == [
        "sidecar"
      ]
      &&
        map (f: f.container) (ofRule probes report.findings) == [
          "web"
        ]
    )
    || throw "one container: ${builtins.toJSON report}";

  # The manifests and the object's identity are the same with and without
  # `accept`.
  scorecard-accept-leaves-the-manifests-alone =
    let
      with' = clusterOf { } (web {
        accept = [
          {
            rule = probes;
            inherit reason;
          }
        ];
      });
      without = clusterOf { } (web { });
      identity =
        cluster:
        builtins.unsafeDiscardStringContext cluster.instances.a.web.raw.deployment.out.identityHash;
    in
    (
      builtins.toJSON (manifests with') == builtins.toJSON (manifests without)
      && identity with' == identity without
      && !(lib.hasInfix reason (builtins.toJSON (manifests with')))
    )
    || throw "accept changed a manifest";

  # An entry that covers no finding is reported, by container when it
  # names one.
  scorecard-accept-reports-an-unused-entry =
    let
      report = reportOf (web {
        accept = [
          {
            rule = probes;
            container = "gone";
            inherit reason;
          }
          {
            rule = "security.noLatestTag";
            inherit reason;
          }
        ];
      });
      unused = ofRule "scorecard.unusedAcceptance" report.findings;
    in
    (
      map (f: f.message) unused == [
        "Deployment 'web' accepts reliability.hasLivenessProbe for container 'gone', but that rule reported no matching finding. Remove the unused `accept` entry."
        "Deployment 'web' accepts security.noLatestTag, but that rule reported no matching finding. Remove the unused `accept` entry."
      ]
      && builtins.all (
        f: f.severity == "warning" && f.kind == "Deployment" && f.resource == "web" && f.instance == "web"
      ) unused
      && report.accepted == [ ]
    )
    || throw "unused: ${builtins.toJSON unused}";

  # An entry for a rule the cluster turned off is not reported, and the
  # report lists the rule as off.
  scorecard-accept-is-quiet-when-the-rule-is-off =
    let
      report =
        (clusterOf
          {
            scorecard.levels.${probes} = {
              level = "off";
              reason = "Probes are checked elsewhere.";
            };
          }
          (web {
            accept = [
              {
                rule = probes;
                inherit reason;
              }
            ];
          })
        ).scorecardReport;
    in
    (
      ofRule "scorecard.unusedAcceptance" report.findings == [ ]
      &&
        report.rulesOff == [
          {
            rule = probes;
            reason = "Probes are checked elsewhere.";
          }
        ]
      && (reportOf (web { })).rulesOff == [ ]
    )
    || throw "rule off: ${builtins.toJSON report.rulesOff}";

  # An entry on any object covers a finding of a rule that judges the whole
  # package.
  scorecard-accept-covers-a-package-rule =
    let
      package = accept: {
        meta.version = "test";
        build =
          { self, scope, ... }:
          let
            workload =
              name: port: extra:
              scope.mkDeployment (
                {
                  inherit name;
                  spec = {
                    selector.matchLabels.app = name;
                    template.spec.containers = [
                      (
                        containerBase
                        // {
                          inherit name;
                          image = "example.test/web:1";
                          ports = [
                            {
                              name = "http";
                              containerPort = port;
                            }
                          ];
                        }
                      )
                    ];
                  };
                }
                // extra
              );
          in
          {
            first = workload "first" 8080 (lib.optionalAttrs (accept != null) { inherit accept; });
            second = workload "second" 9090 { };
            root = {
              resource = self.first;
              requires = [ self.second ];
            };
          };
      };
      rule = "architecture.consistentPortNames";
      plain = ofRule rule (reportOf (package null)).findings;
      report = reportOf (package [
        {
          inherit rule;
          reason = "The two programs name different ports http upstream.";
        }
      ]);
    in
    (
      builtins.length plain == 1
      && accepted plain == [ ]
      && builtins.length (ofRule rule report.accepted) == 1
      && ofRule "scorecard.unusedAcceptance" report.findings == [ ]
    )
    || throw "package rule: ${builtins.toJSON report}";

  # The build refuses an entry with no reason. The same entry with a reason
  # builds.
  scorecard-accept-requires-a-reason =
    refuses
      [
        "scope.mkDeployment for Deployment 'web': the `accept` entry for `reliability.hasLivenessProbe` must set `reason` to a string containing text, not an empty or whitespace-only string. Kix stopped evaluation."
        "Set `reason = \"...\";`"
      ]
      [ { rule = probes; } ]
    &&
      refuses
        [ "must set `reason` to a string containing text, not an empty or whitespace-only string" ]
        [
          {
            rule = probes;
            reason = "";
          }
        ]
    &&
      refuses
        [ "must set `reason` to a string containing text, not an empty or whitespace-only string" ]
        [
          {
            rule = probes;
            reason = " \n\t";
          }
        ]
    && builds [
      {
        rule = probes;
        inherit reason;
      }
    ];

  # A probe rule reports its own probe on main containers and skips init
  # containers. A resource rule reports its own field on every container.
  scorecard-rules-report-one-thing-each =
    let
      deployment = {
        kind = "Deployment";
        spec.template.spec = {
          containers = [
            {
              name = "web";
              livenessProbe = probe;
              resources = {
                requests.cpu = "1";
                limits = {
                  cpu = "1";
                  memory = "1Gi";
                };
              };
            }
          ];
          initContainers = [
            {
              name = "init";
              resources = {
                requests.cpu = "1";
                limits = {
                  cpu = "1";
                  memory = "1Gi";
                };
              };
            }
          ];
        };
      };
      found = rule: map (f: f.container) (rules.reliability.${rule}.check { resource = deployment; });
      got = lib.genAttrs [
        "hasLivenessProbe"
        "hasReadinessProbe"
        "hasCpuRequest"
        "hasMemoryRequest"
        "hasCpuLimit"
        "hasMemoryLimit"
      ] found;
    in
    got == {
      hasLivenessProbe = [ ];
      hasReadinessProbe = [ "web" ];
      hasCpuRequest = [ ];
      hasMemoryRequest = [
        "web"
        "init"
      ];
      hasCpuLimit = [ ];
      hasMemoryLimit = [ ];
    }
    || throw "one thing each: ${builtins.toJSON got}";

  # The build refuses a rule name the registry lacks, a renamed rule, and a
  # field an entry does not take.
  scorecard-accept-refuses-an-unknown-rule =
    refuses
      [
        "`accept` names unknown scorecard rule `reliability.hasLivenesProbe`. Kix stopped evaluation."
        "Did you mean `reliability.hasLivenessProbe`?"
      ]
      [
        {
          rule = "reliability.hasLivenesProbe";
          inherit reason;
        }
      ]
    &&
      refuses
        [ "Replace `reliability.gracefulShutdown` with `reliability.hasTerminationGracePeriod`." ]
        [
          {
            rule = "reliability.gracefulShutdown";
            inherit reason;
          }
        ]
    &&
      (refusal [
        {
          rule = "reliability.hasProbes";
          inherit reason;
        }
      ]).id == "K1272"
    &&
      (refusal [
        {
          rule = "reliability.boundedResources";
          inherit reason;
        }
      ]).id == "K1272"
    &&
      refuses
        [
          "`reliability.boundedResources` is now `reliability.hasCpuRequest`, `reliability.hasMemoryRequest`, `reliability.hasCpuLimit`, and `reliability.hasMemoryLimit`."
        ]
        [
          {
            rule = "reliability.boundedResources";
            inherit reason;
          }
        ]
    &&
      refuses
        [
          "`accept` names unknown scorecard rule `reliability.hasProbes`."
          "`reliability.hasProbes` is now `reliability.hasLivenessProbe` and `reliability.hasReadinessProbe`. Replace this entry with a separate `accept` entry for each new rule that reports a finding here, keeping `reason`."
        ]
        [
          {
            rule = "reliability.hasProbes";
            inherit reason;
          }
        ]
    &&
      refuses
        [
          "unknown field `containers` in `accept` entry. Allowed fields are `rule`, `container`, and `reason`, so Kix stopped evaluation."
        ]
        [
          {
            rule = probes;
            inherit reason;
            containers = [ "web" ];
          }
        ]
    &&
      refuses
        [ "an `accept` entry is missing a string `rule` name. Kix stopped evaluation." ]
        [ { inherit reason; } ]
    && refuses [ "`accept` must be a list of attribute sets, got set. Kix stopped evaluation." ] {
      ${probes} = reason;
    }
    && builds [
      {
        rule = "reliability.hasCpuLimit";
        inherit reason;
      }
    ];

  # The build refuses a check that stops the build, a library warning, and
  # the unused-acceptance finding itself.
  scorecard-accept-refuses-a-guard =
    refuses
      [
        "`accept` cannot suppress `validation.serviceSelectsPods`. Validation and Pod Security checks report objects that would be rejected by Kubernetes, would do nothing, or break a rule Kix depends on, and no package or setting can waive one, so Kix stopped evaluation."
        "Remove this `accept` entry and fix the resource."
      ]
      [
        {
          rule = "validation.serviceSelectsPods";
          inherit reason;
        }
      ]
    &&
      refuses
        [ "`accept` cannot suppress `podSecurity.level`." ]
        [
          {
            rule = "podSecurity.level";
            inherit reason;
          }
        ]
    &&
      refuses
        [ "a warning from the Kix library" ]
        [
          {
            rule = "library.singleReplica";
            inherit reason;
          }
        ]
    &&
      refuses
        [ "packages cannot accept `scorecard.unusedAcceptance`, so Kix stopped evaluation." ]
        [
          {
            rule = "scorecard.unusedAcceptance";
            inherit reason;
          }
        ];

  # The build refuses a rule whose built-in level is `error`, and a rule
  # that judges a namespace. A rule at `info` may be accepted.
  scorecard-accept-refuses-an-error-level-rule =
    refuses
      [
        "`accept` cannot suppress `security.nonRoot` because its default severity is `error`. Packages can accept only `warning` and `info` scorecard rules, so Kix stopped evaluation."
        "add \"run-as-root\" to the package's `meta.unsafe`"
      ]
      [
        {
          rule = "security.nonRoot";
          inherit reason;
        }
      ]
    &&
      refuses
        [ "default severity is `error`" "Remove this `accept` entry and fix the resource." ]
        [
          {
            rule = "reliability.volumeHasSource";
            inherit reason;
          }
        ]
    &&
      refuses
        [ "which checks a whole namespace" ]
        [
          {
            rule = "security.hasNetworkPolicy";
            inherit reason;
          }
        ]
    && builds [
      {
        rule = "governance.hasDescription";
        inherit reason;
      }
    ];

  # A cluster's own rule may be accepted at `warning` and is refused at
  # `error`.
  scorecard-accept-knows-the-clusters-own-rules =
    let
      own = severity: {
        scorecard.rules = rules // {
          house.noSidecar = {
            description = "A workload runs one container";
            level = "manifest";
            inherit severity;
            check =
              { resource, ... }:
              lib.optional (builtins.length (resource.spec.template.spec.containers or [ ]) > 1) {
                message = "more than one container";
              };
          };
        };
      };
      package = web {
        accept = [
          {
            rule = "house.noSidecar";
            inherit reason;
          }
        ];
      };
      report = (clusterOf (own "warning") package).scorecardReport;
    in
    builtins.length (ofRule "house.noSidecar" report.accepted) == 1
    && !(builtins.tryEval (builtins.deepSeq (manifests (clusterOf (own "error") package)) true))
    .success;

  # A chart entry is keyed by `<Kind>/<name>` and covers that object's
  # findings. A key for an object the chart does not render is reported.
  scorecard-accept-matches-a-chart-object =
    let
      entry = [
        {
          rule = probes;
          inherit reason;
        }
      ];
      plain = reportOf (chartPackage { });
      report = reportOf (chartPackage {
        "Deployment/chart-web" = entry;
      });
      stale = reportOf (chartPackage {
        "Deployment/chart-web" = entry;
        "DaemonSet/agent" = entry;
      });
      unused = ofRule "scorecard.unusedAcceptance" stale.findings;
    in
    (
      builtins.length (listed (ofRule probes plain.findings)) == 1
      && builtins.length (ofRule probes report.accepted) == 1
      && listed (ofRule probes report.findings) == [ ]
      && ofRule "scorecard.unusedAcceptance" report.findings == [ ]
      &&
        map (f: f.message) unused == [
          "`accept` on `importChart` targets DaemonSet 'agent' for reliability.hasLivenessProbe, but the chart rendered no resource with that kind and name. Remove the entry or fix its `<Kind>/<name>` key."
        ]
      && (builtins.head unused).kind == "DaemonSet"
      && (builtins.head unused).resource == "agent"
      &&
        builtins.toJSON (manifests (clusterOf { } (chartPackage { }))) == builtins.toJSON (
          manifests (
            clusterOf { } (chartPackage {
              "Deployment/chart-web" = entry;
              "DaemonSet/agent" = entry;
            })
          )
        )
    )
    || throw "chart: ${builtins.toJSON stale.findings}";

  # A chart entry is checked like a builder's, also for an object the chart
  # does not render.
  scorecard-accept-checks-a-chart-entry =
    let
      fails =
        accept:
        !(builtins.tryEval (builtins.deepSeq (clusterOf { } (chartPackage accept)).scorecardReport true))
        .success;
    in
    fails { "Deployment/chart-web" = [ { rule = probes; } ]; }
    && fails { "DaemonSet/agent" = [ { rule = probes; } ]; }
    && fails {
      "chart-web" = [
        {
          rule = probes;
          inherit reason;
        }
      ];
    };

  # Two entries for the same rule and container on one object are refused.
  # Entries for two containers, or for one container and for all, are not.
  scorecard-accept-refuses-a-repeated-entry =
    let
      entry =
        container:
        {
          rule = probes;
          inherit reason;
        }
        // lib.optionalAttrs (container != null) { inherit container; };
    in
    refuses
      [
        "`accept` has duplicate entries for `reliability.hasLivenessProbe` and container 'web'. Kix stopped evaluation."
        "Remove the duplicate `accept` entry."
      ]
      [
        (entry "web")
        (entry "web")
      ]
    &&
      refuses
        [
          "`accept` has duplicate entries for `reliability.hasLivenessProbe` that name no container. Kix stopped evaluation."
        ]
        [
          (entry null)
          (entry null)
        ]
    && builds [
      (entry "web")
      (entry "sidecar")
    ];

  # A package cannot accept a rule that sets `acceptable = false`: the audit
  # of its own grants, and the report of its own unused entries.
  scorecard-accept-refuses-a-rule-that-is-not-acceptable =
    refuses
      [ "packages cannot accept `architecture.noUnsafeGrants`, so Kix stopped evaluation." ]
      [
        {
          rule = "architecture.noUnsafeGrants";
          inherit reason;
        }
      ]
    &&
      refuses
        [ "packages cannot accept `scorecard.unusedAcceptance`, so Kix stopped evaluation." ]
        [
          {
            rule = "scorecard.unusedAcceptance";
            inherit reason;
          }
        ];

  # A level that an entry of `scorecard.exceptions` sets for the rule in one
  # namespace or for one owner wins over the package's entry: the finding
  # stays listed at that level, and the entry is not reported as unused. A
  # level in `scorecard.levels` does not win, unless it sets
  # `honorPackageAcceptances = false`.
  scorecard-accept-yields-to-a-cluster-exception =
    let
      package = web {
        meta.owner = "app-team";
        securityContext.runAsNonRoot = true;
        accept = [
          {
            rule = probes;
            inherit reason;
          }
        ];
      };
      builds' =
        extra: (builtins.tryEval (builtins.deepSeq (manifests (clusterOf extra package)) true)).success;
      exception = target: level: {
        scorecard.exceptions = [
          (
            target
            // {
              rule = probes;
              inherit level;
              reason = "A test.";
            }
          )
        ];
      };
      lowered = (clusterOf (exception { namespace = "a"; } "info") package).scorecardReport;
    in
    (
      builds' strict
      && !(builds' (exception { namespace = "a"; } "error"))
      && !(builds' (exception { owner = "app-team"; } "error"))
      && builds' { scorecard.levels.${probes} = "error"; }
      && !(builds' {
        scorecard.levels.${probes} = {
          level = "error";
          honorPackageAcceptances = false;
        };
      })
      && builtins.length (ofRule probes lowered.findings) == 2
      && builtins.all (f: f.severity == "info") (ofRule probes lowered.findings)
      && lowered.accepted == [ ]
      && ofRule "scorecard.unusedAcceptance" lowered.findings == [ ]
    )
    || throw "exception: ${builtins.toJSON lowered}";

  # `scorecard.unusedAcceptance` takes the cluster's levels, exceptions,
  # and cap like any rule.
  scorecard-unused-acceptance-takes-the-clusters-settings =
    let
      package = web {
        securityContext.runAsNonRoot = true;
        accept = [
          {
            rule = "security.noLatestTag";
            inherit reason;
          }
        ];
      };
      name = "scorecard.unusedAcceptance";
      reportWith = extra: (clusterOf extra package).scorecardReport;
      severities = extra: map (f: f.severity) (ofRule name (reportWith extra).findings);
      level = level: {
        scorecard.levels.${name} = {
          inherit level;
          reason = "A test.";
        };
      };
      off = reportWith (level "off");
    in
    (
      severities { } == [ "warning" ]
      && severities (level "info") == [ "info" ]
      &&
        severities {
          scorecard.exceptions = [
            {
              rule = name;
              namespace = "a";
              level = "info";
              reason = "A test.";
            }
          ];
        } == [ "info" ]
      && severities { scorecard.maxDefaultLevel = "info"; } == [ "info" ]
      && ofRule name off.findings == [ ]
      &&
        off.rulesOff == [
          {
            rule = name;
            reason = "A test.";
          }
        ]
      && builtins.deepSeq (manifests (clusterOf (level "off") package)) true
      && builtins.deepSeq (manifests (clusterOf strict package)) true
      && !(builtins.tryEval (builtins.deepSeq (manifests (clusterOf (level "error") package)) true))
      .success
    )
    || throw "unused settings: ${builtins.toJSON off}";

  # `reliability.hasCpuLimit` sets `dependsOnClusterSettings`. A
  # cluster that asks for no CPU limit gets no finding for a container
  # without one, and the entry that accepts that finding elsewhere is not
  # reported as unused there. The evaluation of every package still
  # reports an entry that covers nothing.
  scorecard-accept-is-quiet-where-a-cluster-setting-removes-the-finding =
    let
      bounded = "reliability.hasCpuLimit";
      package =
        resources:
        web {
          inherit resources;
          containers = [ "web" ];
          accept = [
            {
              rule = bounded;
              reason = "web v1 runs a just-in-time compiler that a CPU limit starves.";
            }
          ];
        };
      noCpuLimit = containerBase.resources // {
        limits = removeAttrs containerBase.resources.limits [ "cpu" ];
      };
      noCpu.cluster.defaultLimits.cpu = "none";
      everywhere.scorecard.reportEveryUnusedAcceptance = true;
      reportWith = extra: resources: (clusterOf extra (package resources)).scorecardReport;
      unused = report: ofRule "scorecard.unusedAcceptance" report.findings;
      default = reportWith { } noCpuLimit;
      relaxed = reportWith noCpu noCpuLimit;
    in
    (
      builtins.length (ofRule bounded default.accepted) == 1
      && unused default == [ ]
      && ofRule bounded (relaxed.findings ++ relaxed.accepted) == [ ]
      && unused relaxed == [ ]
      && builtins.length (unused (reportWith (noCpu // everywhere) noCpuLimit)) == 1
      # An entry that covers nothing under default settings is reported
      # only where every package is evaluated.
      && unused (reportWith { } containerBase.resources) == [ ]
      && builtins.length (unused (reportWith everywhere containerBase.resources)) == 1
    )
    || throw "setting: ${builtins.toJSON default} ${builtins.toJSON relaxed}";

  # An entry for a chart object that the package replaced is reported as
  # unused, with the place to move it to.
  scorecard-accept-reports-an-entry-for-a-replaced-chart-object =
    let
      package = {
        meta.version = "test";
        build =
          { scope, ... }:
          let
            chart = stubHelm.importChart {
              inherit scope;
              chart = "/nix/store/00000000000000000000000000000000-chart";
              releaseName = "stub";
              accept."Deployment/chart-web" = [
                {
                  rule = probes;
                  inherit reason;
                }
              ];
            };
            resources = chart.replaceResource "Deployment" "chart-web" (
              scope.mkDeployment {
                name = "chart-web";
                spec = {
                  selector.matchLabels.app = "chart-web";
                  template.spec.containers = [
                    (
                      containerBase
                      // {
                        name = "app";
                        image = "example.test/web:1";
                      }
                    )
                  ];
                };
              }
            );
          in
          resources.mkParts { root = resources.get "Deployment" "chart-web"; };
      };
      report = reportOf package;
    in
    (
      map (f: f.message) (ofRule "scorecard.unusedAcceptance" report.findings) == [
        "`accept` on `importChart` targets Deployment 'chart-web' for reliability.hasLivenessProbe, but `replaceResource` replaced that chart resource, so this entry matched no finding. Move the `accept` entry to the replacement resource's builder call."
      ]
      && report.accepted == [ ]
      && builtins.length (ofRule probes report.findings) == 1
    )
    || throw "replaced: ${builtins.toJSON report}";

  # Each grant's rule runs for a package that holds the grant, and the
  # finding is accepted by the grant and listed nowhere.
  scorecard-grant-run-as-root-accepts-the-finding =
    grantAccepts "run-as-root"
    &&
      (builtins.head (
        ofRule "security.nonRoot"
          (clusterOf strict (grantCases."run-as-root".package { unsafe = [ "run-as-root" ]; }))
          .scorecardReport.accepted
      )).accepted == {
        by = "grant";
        reason = "The package declares the meta.unsafe grant \"run-as-root\", so it may run containers as root.";
      };

  scorecard-grant-privileged-accepts-the-finding = grantAccepts "privileged";

  scorecard-grant-host-network-accepts-the-finding = grantAccepts "host-network";

  scorecard-grant-cluster-admin-accepts-the-finding = grantAccepts "cluster-admin";
}
