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

  # A Deployment with two containers and no probes.
  web =
    {
      accept ? null,
      containers ? [
        "web"
        "sidecar"
      ],
      securityContext ? { },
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
                      inherit name securityContext;
                      image = "example.test/web:1";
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

  probes = "reliability.hasProbes";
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
    scorecard.maxSeverity = "error";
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
      builtins.length (ofRule probes plain.findings) == 4
      && plain.summary.accepted == 0
      && plain.accepted == [ ]
      && accepted report.findings == [ ]
      && listed report.accepted == [ ]
      && builtins.length marked == 4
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
      && report.summary.accepted == 4
      && report.summary.warnings == plain.summary.warnings - 4
      && report.summary.total == plain.summary.total - 4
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
        "sidecar"
      ]
      &&
        map (f: f.container) (ofRule probes report.findings) == [
          "web"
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
        "Deployment 'web' accepts reliability.hasProbes for container 'gone', and that rule reports nothing there. Remove the entry."
        "Deployment 'web' accepts security.noLatestTag, and that rule reports nothing there. Remove the entry."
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
        (clusterOf { scorecard.ruleOverrides.byRule.${probes}.enabled = false; } (web {
          accept = [
            {
              rule = probes;
              inherit reason;
            }
          ];
        })).scorecardReport;
    in
    (
      ofRule "scorecard.unusedAcceptance" report.findings == [ ]
      &&
        report.rulesOff == [
          {
            rule = probes;
            reason = null;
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
        "scope.mkDeployment for Deployment 'web': the `accept` entry for `reliability.hasProbes` gives no reason."
        "Add `reason = \"...\";`."
      ]
      [ { rule = probes; } ]
    &&
      refuses
        [ "gives no reason" ]
        [
          {
            rule = probes;
            reason = "";
          }
        ]
    && builds [
      {
        rule = probes;
        inherit reason;
      }
    ];

  # The build refuses a rule name the registry lacks, a renamed rule, and a
  # field an entry does not take.
  scorecard-accept-refuses-an-unknown-rule =
    refuses
      [
        "`accept` names the rule `reliability.hasProbe`, and no scorecard rule has that name."
        "Did you mean `reliability.hasProbes`?"
      ]
      [
        {
          rule = "reliability.hasProbe";
          inherit reason;
        }
      ]
    &&
      refuses
        [ "`reliability.hasResourceLimits` is now `reliability.boundedResources`." ]
        [
          {
            rule = "reliability.hasResourceLimits";
            inherit reason;
          }
        ]
    &&
      refuses
        [ "sets `containers`. An entry takes only `rule`, `container`, and `reason`." ]
        [
          {
            rule = probes;
            inherit reason;
            containers = [ "web" ];
          }
        ]
    && refuses [ "an `accept` entry names no rule." ] [ { inherit reason; } ]
    && refuses [ "`accept` is a set, and it takes a list of entries." ] { ${probes} = reason; }
    && builds [
      {
        rule = "reliability.boundedResources";
        inherit reason;
      }
    ];

  # The build refuses a check that stops the build, a library warning, and
  # the unused-acceptance finding itself.
  scorecard-accept-refuses-a-guard =
    refuses
      [
        "`accept` names `validation.serviceSelectsPods`, a check that cannot be accepted."
        "Remove the entry and fix what the check reports."
      ]
      [
        {
          rule = "validation.serviceSelectsPods";
          inherit reason;
        }
      ]
    &&
      refuses
        [ "`podSecurity.level`, a check that cannot be accepted" ]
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
        [ "which cannot be accepted" ]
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
        "`accept` names `security.nonRoot`, whose level is `error`. A package can accept only a rule whose built-in level is `warning` or `info`."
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
        [ "whose level is `error`" "Remove the entry and fix what the rule reports." ]
        [
          {
            rule = "reliability.volumeHasSource";
            inherit reason;
          }
        ]
    &&
      refuses
        [ "which Kix judges for a whole namespace" ]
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
      builtins.length (listed (ofRule probes plain.findings)) == 2
      && builtins.length (ofRule probes report.accepted) == 2
      && listed (ofRule probes report.findings) == [ ]
      && ofRule "scorecard.unusedAcceptance" report.findings == [ ]
      &&
        map (f: f.message) unused == [
          "`accept` names DaemonSet 'agent' for reliability.hasProbes, and the chart renders no such object. Remove the entry, or correct its key."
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
        reason = "The package holds the meta.unsafe grant \"run-as-root\": it may run containers as root.";
      };

  scorecard-grant-privileged-accepts-the-finding = grantAccepts "privileged";

  scorecard-grant-host-network-accepts-the-finding = grantAccepts "host-network";

  scorecard-grant-cluster-admin-accepts-the-finding = grantAccepts "cluster-admin";
}
